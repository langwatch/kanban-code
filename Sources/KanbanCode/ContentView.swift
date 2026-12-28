import SwiftUI
import AppKit
import Combine
import KanbanCodeCore

/// Bundles all parameters for the launch confirmation dialog.
/// Used with `.sheet(item:)` to guarantee all values are captured atomically.
struct LaunchConfig: Identifiable {
    let id = UUID()
    let cardId: String
    let projectPath: String
    let prompt: String
    let worktreeName: String?
    let hasExistingWorktree: Bool
    let isGitRepo: Bool
    let hasRemoteConfig: Bool
    let remoteHost: String?
    let isResume: Bool
    let sessionId: String?
    let promptImagePaths: [String]
    let assistant: CodingAssistant
    let apiServiceId: String?
    let modelOverride: String?

    init(
        cardId: String,
        projectPath: String,
        prompt: String,
        worktreeName: String? = nil,
        hasExistingWorktree: Bool = false,
        isGitRepo: Bool = false,
        hasRemoteConfig: Bool = false,
        remoteHost: String? = nil,
        isResume: Bool = false,
        sessionId: String? = nil,
        promptImagePaths: [String] = [],
        assistant: CodingAssistant = .claude,
        apiServiceId: String? = nil,
        modelOverride: String? = nil
    ) {
        self.cardId = cardId
        self.projectPath = projectPath
        self.prompt = prompt
        self.worktreeName = worktreeName
        self.hasExistingWorktree = hasExistingWorktree
        self.isGitRepo = isGitRepo
        self.hasRemoteConfig = hasRemoteConfig
        self.remoteHost = remoteHost
        self.isResume = isResume
        self.sessionId = sessionId
        self.promptImagePaths = promptImagePaths
        self.assistant = assistant
        self.apiServiceId = apiServiceId
        self.modelOverride = modelOverride
    }
}

/// Tiny Identifiable wrapper so `.sheet(item:)` can present the rename dialog
/// keyed on the channel name.
private struct RenameTarget: Identifiable, Equatable {
    let name: String
    var id: String { name }
}

private struct SubagentManagerTarget: Identifiable, Equatable {
    let parentId: String
    var id: String { parentId }
}

private enum DrawerNavigationTarget: Equatable {
    case card(String)
    case channel(String)
    case dm(ChannelParticipant)

    init?(_ drawer: Drawer) {
        switch drawer {
        case .none:
            return nil
        case .card(let id):
            self = .card(id)
        case .channel(let name):
            self = .channel(name)
        case .dm(let participant):
            self = .dm(participant)
        }
    }
}

struct ContentView: View {
    // Properties are internal (not private) to allow extensions in separate files
    @State var store: BoardStore
    @State var orchestrator: BackgroundOrchestrator
    @State var channelsWatcher: ChannelsWatcher = ChannelsWatcher()
    @State var shareController: ChannelShareController = ChannelShareController()
    @State var searchInitialQuery = ""
    @State var terminalHadFocusBeforeSearch = false
    @State var deepSearchTrigger = false
    @AppStorage("showBoardInExpanded") var showBoardInExpanded = false
    @State var sidebarVisibility: NavigationSplitViewVisibility = .detailOnly
    @State var showNewTask = false
    @State var showOnboarding = false
    @State var showCreateChannel = false
    @State var renameChannelName: String? = nil
    @AppStorage("appearanceMode") var appearanceMode: AppearanceMode = .auto
    /// The board leaves out the cards agents created (subagents, tasks
    /// from agents and Laze). Per Mac.
    @AppStorage("hidesAgentCards") var hidesAgentCards = false
    @AppStorage("boardViewMode") var boardViewModeRaw = BoardViewMode.kanban.rawValue
    @State var showProcessManager = false
    @AppStorage("killTmuxOnQuit") var killTmuxOnQuit = true
    @AppStorage("uiTextSize") var uiTextSize: Int = 1
    @AppStorage("detailExpanded") var detailExpandedPersisted = false
    @AppStorage("selectedCardId") var selectedCardIdPersisted = ""
    @State var showAddFromPath = false
    @State var isDroppingFolder = false
    @State var isDroppingImage = false
    @State var addFromPathText = ""
    @State var renamingCardId: String?
    @State var pendingTerminalSession: String?
    @State var showAddLinkCardId: String?
    @State private var subagentManagerTarget: SubagentManagerTarget?
    @State var launchConfig: LaunchConfig?
    @State var syncStatuses: [String: SyncStatus] = [:]
    @State var isSyncRefreshing = false
    @State var showSyncPopover = false
    @State var showBoxdPopover = false
    @State var rawSyncOutput = ""
    @State var editingQueuedPromptId: String?
    @State var channelGithubBaseURLByCardId: [String: String] = [:]
    @State var channelDraftImages: [String: [Data]] = [:]
    @State var dmDraftImages: [String: [Data]] = [:]
    @State var activeDialog: DialogState = .none
    @State private var navigationBackStack: [DrawerNavigationTarget] = []
    @State private var navigationForwardStack: [DrawerNavigationTarget] = []
    @State private var suppressNextNavigationRecord = false
    @State private var channelFocusRequestToken = 0
    // showSearch and isExpandedDetail live in AppState (store.state.paletteOpen / detailExpanded)
    var showSearch: Bool {
        get { store.state.paletteOpen }
        nonmutating set { store.dispatch(.setPaletteOpen(newValue)) }
    }
    var isExpandedDetail: Bool {
        get { store.state.detailExpanded }
        nonmutating set { store.dispatch(.setDetailExpanded(newValue)) }
    }
    @State var detailTab: DetailTab = .terminal
    @State var actionsMenuProvider = ActionsMenuProvider()
    @AppStorage("preferredEditorBundleId") var editorBundleId: String = "dev.zed.Zed"
    @AppStorage("selectedProject") var selectedProjectPersisted: String = ""
    @AppStorage("defaultAssistant") var defaultAssistantRaw: String = CodingAssistant.claude.rawValue
    var defaultAssistant: CodingAssistant {
        CodingAssistant(rawValue: defaultAssistantRaw) ?? .claude
    }
    let settingsStore: SettingsStore
    let assistantRegistry: CodingAssistantRegistry
    let launcher: LaunchSession
    let tmuxAdapter: RoutingTmuxAdapter
    let boxdSupervisor: BoxdMachineSupervisor
    let engine: MasterEngine
    let systemTray = SystemTray()
    let mutagenAdapter = MutagenAdapter()
    let hookEventsPath: String
    let settingsFilePath: String

    @State var pendingWorktreeCleanup: WorktreeCleanupInfo?
    /// Machine picked in the last launch dialog, consumed by the launch.
    @State var pendingMachineChoice: BoxdMachineChoice?
    /// Machines in the boxd org, refreshed when a launch dialog opens.
    @State var boxdMachineNames: [String] = []
    @State var boxdAvailable = true
    @State var shouldFocusTerminal = false
    @State var keyMonitor: Any?

    private var boardViewMode: BoardViewMode {
        BoardViewMode(rawValue: boardViewModeRaw) ?? .kanban
    }

    private var viewModePicker: some View {
        Picker("View", selection: viewModePickerBinding) {
            ForEach(BoardViewMode.allCases, id: \.self) { mode in
                Image(systemName: mode.icon)
                    .tag(Optional(mode))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    /// Binding for the view mode picker — toggles between kanban and expanded+sidebar.
    private var viewModePickerBinding: Binding<BoardViewMode?> {
        Binding(
            get: { isExpandedDetail ? .list : .kanban },
            set: { newMode in
                guard let newMode else { return }
                if newMode == .list {
                    isExpandedDetail = true
                    showBoardInExpanded = true
                } else {
                    isExpandedDetail = false
                }
                boardViewModeRaw = newMode.rawValue
            }
        )
    }

    private var showInspector: Binding<Bool> {
        Binding(
            get: { store.state.openDrawer != .none },
            set: { visible in
                if !visible { store.dispatch(.closeDrawer) }
            }
        )
    }

    init() {
        let services = AppComposition.shared
        _store = State(initialValue: services.store)
        _orchestrator = State(initialValue: services.orchestrator)
        self.settingsStore = services.settingsStore
        self.assistantRegistry = services.assistantRegistry
        self.launcher = services.launcher
        self.tmuxAdapter = services.tmuxAdapter
        self.boxdSupervisor = services.boxdSupervisor
        self.engine = services.engine
        self.hookEventsPath = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".kanban-code/hook-events.jsonl")
        self.settingsFilePath = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".kanban-code/settings.json")

        // Set sidebar visibility synchronously too
        if UserDefaults.standard.bool(forKey: "detailExpanded") && UserDefaults.standard.bool(forKey: "showBoardInExpanded") {
            _sidebarVisibility = State(initialValue: .doubleColumn)
        }
    }

    static func loadEnabledAssistants() -> [CodingAssistant] {
        let settingsPath = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".kanban-code/settings.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
              let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
            return CodingAssistant.allCases
        }
        return settings.enabledAssistants
    }

    /// Tells the attention policy which tab of the open card is on screen.
    private func reportPresenceTab() {
        let tab: String
        switch detailTab {
        case .terminal: tab = "terminal"
        case .history: tab = "chat"
        default: tab = detailTab.rawValue
        }
        MacPresenceMonitor.shared.setTab(tab)
    }

    private func updateRegisteredAssistants(_ enabled: [CodingAssistant]) {
        for assistant in CodingAssistant.allCases {
            if enabled.contains(assistant) {
                // Re-register if not already registered
                if assistantRegistry.discovery(for: assistant) == nil {
                    switch assistant {
                    case .claude:
                        assistantRegistry.register(.claude, discovery: ClaudeCodeSessionDiscovery(), detector: ClaudeCodeActivityDetector(), store: ClaudeCodeSessionStore())
                    case .gemini:
                        assistantRegistry.register(.gemini, discovery: GeminiSessionDiscovery(), detector: GeminiActivityDetector(), store: GeminiSessionStore())
                    case .codex:
                        assistantRegistry.register(.codex, discovery: CodexSessionDiscovery(), detector: CodexActivityDetector(), store: CodexSessionStore())
                    }
                }
            } else {
                assistantRegistry.unregister(assistant)
            }
        }
    }

    private var boardView: some View {
        RenderDiagnostics.measure(
            "ContentView.boardView",
            metadata: "cards=\(store.state.cards.count) selected=\(store.state.selectedCardId?.prefix(12) ?? "none")"
        ) {
            let cleanupBranchCounts = activeWorktreeBranchCounts
            return BoardView(
            store: store,
            onOpenChannel: { name in store.dispatch(.selectChannel(name: name)) },
            onNewChannel: { showCreateChannel = true },
            onDeleteChannel: { name in presentDialog(.confirmDeleteChannel(name: name)) },
            onRenameChannel: { name in renameChannelName = name },
            unreadCountForChannel: { ch in unreadCount(for: ch) },
            onlineCountForChannel: { ch in onlineCount(for: ch) },
            onStartCard: { cardId in startCard(cardId: cardId) },
            onResumeCard: { cardId in resumeCard(cardId: cardId) },
            onForkCard: { cardId, _ in presentForkDialog(cardId: cardId) },
            onCopyResumeCmd: { cardId in copyResumeCommand(cardId: cardId) },
            onCopyConversationMarkdown: { cardId in copyConversationMarkdown(cardId: cardId) },
            onShowSubagents: { cardId in showSubagents(for: cardId) },
            onTrimSession: { cardId in presentDialog(.confirmTrimSession(cardId: cardId)) },
            onDiscoverCard: { cardId in discoverBranches(cardId: cardId) },
            onCleanupWorktree: { cardId in Task { await cleanupWorktree(cardId: cardId) } },
            canCleanupWorktree: { cardId in
                guard let link = store.state.links[cardId] else { return false }
                return canCleanupWorktree(
                    cardId: cardId,
                    branch: link.worktreeLink?.branch,
                    manuallyArchived: link.manuallyArchived,
                    activeBranchCounts: cleanupBranchCounts
                )
            },
            onArchiveCard: { cardId in archiveCard(cardId: cardId) },
            onDeleteCard: { cardId in presentDialog(.confirmDelete(cardId: cardId)) },
            onSetCardPinned: { cardId, isPinned in
                store.dispatch(.setCardPinned(cardId: cardId, isPinned: isPinned))
            },
            onSetSelfCompactContextThreshold: { cardId, threshold in
                store.dispatch(.setSelfCompactContextThreshold(cardId: cardId, thresholdTokens: threshold))
            },
            availableProjects: projectList,
            onMoveToProject: { cardId, projectPath in
                let name = projectList.first(where: { $0.path == projectPath })?.name ?? (projectPath as NSString).lastPathComponent
                presentDialog(.confirmMoveToProject(cardId: cardId, projectPath: projectPath, projectName: name))
            },
            onMoveToFolder: { cardId in selectFolderForMove(cardId: cardId) },
            enabledAssistants: assistantRegistry.available,
            onMigrateAssistant: { cardId, target in
                presentDialog(.confirmMigration(cardId: cardId, targetAssistant: target, recentTurnLimit: nil))
            },
            onRefreshBacklog: { Task { await store.refreshBacklog() } },
            canDropCard: { card, column in
                CardDropIntent.resolve(card, to: column).isAllowed
            },
            onDropCard: { cardId, column in handleDrop(cardId: cardId, to: column) },
            onMergeCards: { sourceId, targetId in
                store.dispatch(.mergeCards(sourceId: sourceId, targetId: targetId))
            },
            onNewTask: { presentNewTask() },
            onCardClicked: { cardId in
                if store.state.cards.first(where: { $0.id == cardId })?.link.tmuxLink != nil {
                    shouldFocusTerminal = true
                }
            },
            onColumnBackgroundClick: { column in
                handleColumnBackgroundClick(column)
            }
            )
        }
    }

    /// List view for sidebar — no top padding, marked as sidebar context.
    private var sidebarListView: some View {
        RenderDiagnostics.measure(
            "ContentView.sidebarListView",
            metadata: "cards=\(store.state.cards.count) channels=\(store.state.channels.count)"
        ) {
            let cleanupBranchCounts = activeWorktreeBranchCounts
            return ListBoardView(
            store: store,
            onOpenChannel: { name in store.dispatch(.selectChannel(name: name)) },
            onNewChannel: { showCreateChannel = true },
            onDeleteChannel: { name in presentDialog(.confirmDeleteChannel(name: name)) },
            onRenameChannel: { name in renameChannelName = name },
            unreadCountForChannel: { ch in unreadCount(for: ch) },
            onlineCountForChannel: { ch in onlineCount(for: ch) },
            onStartCard: { cardId in startCard(cardId: cardId) },
            onResumeCard: { cardId in resumeCard(cardId: cardId) },
            onForkCard: { cardId, _ in presentForkDialog(cardId: cardId) },
            onCopyResumeCmd: { cardId in copyResumeCommand(cardId: cardId) },
            onCopyConversationMarkdown: { cardId in copyConversationMarkdown(cardId: cardId) },
            onShowSubagents: { cardId in showSubagents(for: cardId) },
            onTrimSession: { cardId in presentDialog(.confirmTrimSession(cardId: cardId)) },
            onSetCardPinned: { cardId, isPinned in
                store.dispatch(.setCardPinned(cardId: cardId, isPinned: isPinned))
            },
            onSetSelfCompactContextThreshold: { cardId, threshold in
                store.dispatch(.setSelfCompactContextThreshold(cardId: cardId, thresholdTokens: threshold))
            },
            onDiscoverCard: { cardId in discoverBranches(cardId: cardId) },
            onCleanupWorktree: { cardId in Task { await cleanupWorktree(cardId: cardId) } },
            canCleanupWorktree: { cardId in
                guard let link = store.state.links[cardId] else { return false }
                return canCleanupWorktree(
                    cardId: cardId,
                    branch: link.worktreeLink?.branch,
                    manuallyArchived: link.manuallyArchived,
                    activeBranchCounts: cleanupBranchCounts
                )
            },
            onArchiveCard: { cardId in archiveCard(cardId: cardId) },
            onDeleteCard: { cardId in presentDialog(.confirmDelete(cardId: cardId)) },
            availableProjects: projectList,
            onMoveToProject: { cardId, projectPath in
                let name = projectList.first(where: { $0.path == projectPath })?.name ?? (projectPath as NSString).lastPathComponent
                presentDialog(.confirmMoveToProject(cardId: cardId, projectPath: projectPath, projectName: name))
            },
            onMoveToFolder: { cardId in selectFolderForMove(cardId: cardId) },
            enabledAssistants: assistantRegistry.available,
            onMigrateAssistant: { cardId, target in
                presentDialog(.confirmMigration(cardId: cardId, targetAssistant: target, recentTurnLimit: nil))
            },
            onRefreshBacklog: { Task { await store.refreshBacklog() } },
            onDropCard: { cardId, column in handleDrop(cardId: cardId, to: column) },
            onMergeCards: { sourceId, targetId in
                store.dispatch(.mergeCards(sourceId: sourceId, targetId: targetId))
            },
            canDropCard: { card, column in
                CardDropIntent.resolve(card, to: column).isAllowed
            },
            onNewTask: { showNewTask = true },
            onCardClicked: { cardId in
                if store.state.cards.first(where: { $0.id == cardId })?.link.tmuxLink != nil {
                    shouldFocusTerminal = true
                }
            },
            onRenameCard: { cardId, name in
                store.dispatch(.renameCard(cardId: cardId, name: name))
            },
            inSidebar: true
            )
        }
    }

    /// Sidebar content for expanded mode — always list view.
    /// Toolbar items only included when sidebar is visible to avoid duplication in window toolbar.
    /// Shows or hides the cards agents created.
    private var hideAgentCardsButton: some View {
        Button { hidesAgentCards.toggle() } label: {
            Image(systemName: hidesAgentCards ? "person.crop.circle.fill" : "person.crop.circle")
        }
        .help(hidesAgentCards
              ? "Only the cards you created show. Click to show the cards agents created too"
              : "Hide the cards agents created")
        .accessibilityIdentifier("hideAgentCards")
    }

    private var sidebarContent: some View {
        sidebarListView
            .toolbar {
                // The live visibility, not the persisted flag: the flag can
                // still say "open" from a past session while the sidebar is
                // hidden, and its items would then double the detail's.
                if sidebarVisibility != .detailOnly {
                    ToolbarItemGroup(placement: .automatic) {
                        Button { presentNewTask() } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .help("New task (⌘N)")

                        Button { showCreateChannel = true } label: {
                            Image(systemName: "number")
                        }
                        .help("New chat channel")

                        hideAgentCardsButton

                        Button { Task { await store.reconcile() } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(store.state.isLoading)
                        .help("Refresh sessions")

                        Button {
                            appearanceMode = appearanceMode.next
                            applyAppearance()
                        } label: {
                            Image(systemName: appearanceMode.icon)
                        }
                        .help(appearanceMode.helpText)
                    }
                }
            }
    }

    /// Cmd+Enter on a card: what its status bar offers, the machine when a
    /// live session waits on a paused one, the assistant otherwise.
    func resumeCardOrMachine(cardId: String) {
        guard let card = store.state.cards.first(where: { $0.id == cardId }) else { return }
        switch card.sessionStatus {
        case .machine(let state) where state.canResume:
            resumeMachine(for: cardId)
        case .ended, .failed:
            resumeCard(cardId: cardId)
        default:
            return
        }
    }

    /// "Resume machine" on a card. The machine comes back first. A paused
    /// machine still has its tmux session, so the terminal attaches to it. A
    /// machine that was stopped boots without it; the assistant is then
    /// resumed on the machine right away, with the transcript pushed, instead
    /// of the card dropping to a second resume screen.
    func resumeMachine(for cardId: String) {
        guard let card = store.state.cards.first(where: { $0.id == cardId }),
              let remote = card.link.remote else { return }
        let machineName = remote.machineName
        let sessionName = MachineResumeFollowUp.sessionName(for: card.link)
        Task {
            guard await AppServices.resumeMachine(machineName),
                  let current = store.state.links[cardId] else { return }
            let alive = await boxdSupervisor.hasSession(machineName: machineName, sessionName: sessionName)
            switch MachineResumeFollowUp.decide(link: current, sessionAlive: alive) {
            case .attach, .nothing:
                return
            case .resumeAssistant(let sessionName):
                KanbanCodeLog.info("resume", "\(sessionName) is gone from \(machineName), resuming \(current.effectiveAssistant.displayName) there")
                executeResume(
                    cardId: cardId,
                    runRemotely: true,
                    commandOverride: nil,
                    assistant: current.effectiveAssistant,
                    serviceIdOverride: current.apiServiceId,
                    modelOverride: current.modelOverride,
                    machineChoice: .existing(machineName)
                )
            }
        }
    }

    /// Shared factory for CardDetailView — used by both the inspector and expanded mode.
    private func makeCardDetailView(card: KanbanCodeCard) -> CardDetailView {
        CardDetailView(
            card: card,
            sessionStore: assistantRegistry.store(for: card.link.effectiveAssistant) ?? store.sessionStore,
            selectedTab: $detailTab,
            pendingTerminalSession: $pendingTerminalSession,
            onResume: {
                if card.link.sessionLink != nil {
                    resumeCard(cardId: card.id)
                } else {
                    startCard(cardId: card.id)
                }
            },
            onResumeMachine: { resumeMachine(for: card.id) },
            onRename: { name in
                store.dispatch(.renameCard(cardId: card.id, name: name))
            },
            onSetPinned: { isPinned in
                store.dispatch(.setCardPinned(cardId: card.id, isPinned: isPinned))
            },
            onSetSelfCompactContextThreshold: { threshold in
                store.dispatch(.setSelfCompactContextThreshold(cardId: card.id, thresholdTokens: threshold))
            },
            subagentCount: subagentCount(for: card.id),
            onShowSubagents: { showSubagents(for: card.id) },
            onFork: { keepWorktree in forkCard(cardId: card.id, keepWorktree: keepWorktree) },
            onDismiss: { store.dispatch(.selectCard(cardId: nil)) },
            onUnlink: { linkType in
                store.dispatch(.unlinkFromCard(cardId: card.id, linkType: linkType))
            },
            onAddBranch: { branch in
                store.dispatch(.addBranchToCard(cardId: card.id, branch: branch))
            },
            onAddIssue: { number in
                store.dispatch(.addIssueLinkToCard(cardId: card.id, issueNumber: number))
            },
            onAddPR: { number in
                store.dispatch(.addPRToCard(cardId: card.id, prNumber: number))
            },
            onCleanupWorktree: {
                Task { await cleanupWorktree(cardId: card.id) }
            },
            canCleanupWorktree: canCleanupWorktree(for: card),
            onDeleteCard: {
                presentDialog(.confirmDelete(cardId: card.id))
            },
            onCreateTerminal: {
                createExtraTerminal(cardId: card.id)
            },
            onKillTerminal: { sessionName in
                store.dispatch(.killTerminal(cardId: card.id, sessionName: sessionName))
            },
            onRenameTerminal: { sessionName, label in
                store.dispatch(.renameTerminalTab(cardId: card.id, sessionName: sessionName, label: label))
            },
            onReorderTerminal: { sessionName, beforeSession in
                store.dispatch(.reorderTerminalTab(cardId: card.id, sessionName: sessionName, beforeSession: beforeSession))
            },
            onPRMerged: { prNumber in
                store.dispatch(.markPRMerged(cardId: card.id, prNumber: prNumber))
            },
            onCancelLaunch: {
                store.dispatch(.cancelLaunch(cardId: card.id))
            },
            onAddQueuedPrompt: { prompt in
                store.dispatch(.addQueuedPrompt(cardId: card.id, prompt: prompt, placement: .back))
            },
            onUpdateQueuedPrompt: { promptId, body, sendAuto in
                store.dispatch(.updateQueuedPrompt(cardId: card.id, promptId: promptId, body: body, sendAutomatically: sendAuto))
            },
            onRemoveQueuedPrompt: { promptId in
                store.dispatch(.removeQueuedPrompt(cardId: card.id, promptId: promptId))
            },
            onSendQueuedPrompt: { promptId in
                store.dispatch(.sendQueuedPrompt(cardId: card.id, promptId: promptId))
            },
            onReorderQueuedPrompts: { promptIds in
                store.dispatch(.reorderQueuedPrompts(cardId: card.id, promptIds: promptIds))
            },
            onEditingQueuedPrompt: { promptId in
                if let prev = editingQueuedPromptId {
                    orchestrator.clearPromptEditing(prev)
                }
                editingQueuedPromptId = promptId
                if let promptId {
                    orchestrator.markPromptEditing(promptId)
                }
            },
            onAddBrowserTab: { tabId, url in
                store.dispatch(.addBrowserTab(cardId: card.id, tabId: tabId, url: url))
            },
            onRemoveBrowserTab: { tabId in
                store.dispatch(.removeBrowserTab(cardId: card.id, tabId: tabId))
            },
            onUpdateBrowserTab: { tabId, url, title in
                store.dispatch(.updateBrowserTab(cardId: card.id, tabId: tabId, url: url, title: title))
            },
            onDiscover: { discoverBranches(cardId: card.id) },
            onUpdatePrompt: { body, imagePaths in
                store.dispatch(.updatePrompt(cardId: card.id, body: body, imagePaths: imagePaths))
            },
            availableProjects: projectList,
            onMoveToProject: { projectPath in
                let name = projectList.first(where: { $0.path == projectPath })?.name ?? (projectPath as NSString).lastPathComponent
                presentDialog(.confirmMoveToProject(cardId: card.id, projectPath: projectPath, projectName: name))
            },
            onMoveToFolder: { selectFolderForMove(cardId: card.id) },
            enabledAssistants: assistantRegistry.available,
            onMigrateAssistant: { target in
                presentDialog(.confirmMigration(cardId: card.id, targetAssistant: target, recentTurnLimit: nil))
            },
            onTrimSession: {
                presentDialog(.confirmTrimSession(cardId: card.id))
            },
            actionsMenuProvider: actionsMenuProvider,
            focusTerminal: $shouldFocusTerminal,
            isExpanded: Binding(
                get: { isExpandedDetail },
                set: { isExpandedDetail = $0 }
            ),
            isDroppingImage: $isDroppingImage
        )
    }

    private func copyConversationMarkdown(cardId: String) {
        guard let card = store.state.cards.first(where: { $0.id == cardId }) else { return }
        guard let sessionPath = card.link.sessionLink?.sessionPath ?? card.session?.jsonlPath else {
            store.dispatch(.setNotice("No conversation transcript found", kind: .warning))
            return
        }

        let title = card.displayTitle
        let assistant = card.link.effectiveAssistant
        let sessionId = card.link.sessionLink?.sessionId ?? card.session?.id
        let sessionStore = assistantRegistry.store(for: assistant) ?? store.sessionStore
        let exportStart = RenderDiagnostics.mark()

        Task {
            do {
                let markdown = try await Task.detached(priority: .utility) {
                    try await ConversationMarkdownExporter.exportMarkdown(
                        title: title,
                        assistant: assistant,
                        sessionId: sessionId,
                        sessionPath: sessionPath,
                        sessionStore: sessionStore
                    )
                }.value

                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(markdown, forType: .string)
                store.dispatch(.setNotice("Conversation markdown copied to clipboard", kind: .success))
                RenderDiagnostics.logIfSlow(
                    "ContentView.copyConversationMarkdown",
                    since: exportStart,
                    thresholdMs: 100,
                    metadata: "card=\(cardId.prefix(12)) assistant=\(assistant.rawValue) path=\((sessionPath as NSString).lastPathComponent)"
                )
            } catch {
                KanbanCodeLog.error("conversation-export", "Failed to export markdown for card \(cardId.prefix(12)): \(error)")
                store.dispatch(.setError("Failed to copy conversation markdown: \(error.localizedDescription)"))
            }
        }
    }

    private func copyChannelConversationMarkdown(channelName: String) {
        let exportStart = RenderDiagnostics.mark()
        Task {
            let markdown = await Task.detached(priority: .utility) {
                let channelsStore = ChannelsStore()
                let messages = await channelsStore.loadMessages(channel: channelName, limit: nil)
                return ChannelConversationMarkdownExporter.markdown(
                    channelName: channelName,
                    messages: messages
                )
            }.value

            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(markdown, forType: .string)
            store.dispatch(.setNotice("Channel conversation markdown copied to clipboard", kind: .success))
            RenderDiagnostics.logIfSlow(
                "ContentView.copyChannelConversationMarkdown",
                since: exportStart,
                thresholdMs: 100,
                metadata: "channel=\(channelName)"
            )
        }
    }

    @ViewBuilder
    private var inspectorContent: some View {
        if let dm = store.state.selectedDMParticipant {
            dmChatContent(other: dm)
        } else if let name = store.state.selectedChannelName,
                  let ch = store.state.channels.first(where: { $0.name == name }) {
            channelChatContent(channel: ch)
        } else if let card = store.state.selectedCard {
            makeCardDetailView(card: card)
        }
    }

    /// Empty state shown in expanded mode when no card is selected.
    private var expandedEmptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 48))
                .foregroundStyle(.quaternary)
            Text("Select a session or start a new one")
                .font(.app(.title3))
                .foregroundStyle(.secondary)
            Text("⌘N to create a new task")
                .font(.app(.caption))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var boardWithOverlays: some View {
        Group {
            if isExpandedDetail {
                if let dm = store.state.selectedDMParticipant {
                    dmChatContent(other: dm)
                } else if let name = store.state.selectedChannelName,
                          let ch = store.state.channels.first(where: { $0.name == name }) {
                    channelChatContent(channel: ch)
                } else if let card = store.state.selectedCard {
                    makeCardDetailView(card: card)
                } else {
                    expandedEmptyState
                }
            } else {
                // Normal: kanban board with inspector.
                // When a channel/DM is selected the inspector shows chat instead of card detail.
                boardView
                    .ignoresSafeArea(edges: .top)
                    .detailInspector(isPresented: showInspector) { inspectorContent }
            }
        }
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .navigationTitle("")
            .onChange(of: store.state.selectedCardId) { previousCardId, _ in
                // A machine brought back for a look, with nothing done on it,
                // goes back to standby when its card leaves focus.
                if let previousCardId,
                   let previous = store.state.links[previousCardId]?.remote, previous.mode == .boxd,
                   let supervisor = AppServices.boxdSupervisor {
                    let machine = previous.machineName
                    Task { await supervisor.pauseIfPeek(machineName: machine) }
                }
                if let cardId = store.state.selectedCardId,
                   let card = store.state.cards.first(where: { $0.id == cardId }) {
                    detailTab = DetailTab.initialTab(for: card)
                    // Auto-focus terminal on any card switch (not just click).
                    // Covers Cmd+K, arrow nav, notification taps, url deep-links.
                    if card.link.tmuxLink != nil {
                        shouldFocusTerminal = true
                    }
                }
                selectedCardIdPersisted = store.state.selectedCardId ?? ""
            }
            .onChange(of: store.state.openDrawer) { oldValue, newValue in
                recordNavigationChange(from: oldValue, to: newValue)
            }
            .onChange(of: store.state.detailExpanded) {
                if !store.state.detailExpanded {
                    showBoardInExpanded = false
                    sidebarVisibility = .detailOnly
                    boardViewModeRaw = BoardViewMode.kanban.rawValue
                }
                detailExpandedPersisted = store.state.detailExpanded
            }
            .onChange(of: showBoardInExpanded) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    sidebarVisibility = (isExpandedDetail && showBoardInExpanded)
                        ? .doubleColumn : .detailOnly
                }
            }
            .onChange(of: sidebarVisibility) {
                // Sync built-in sidebar toggle back to our state
                showBoardInExpanded = (sidebarVisibility != .detailOnly)
            }
            .overlay {
                FolderDropZone(isTargeted: $isDroppingFolder) { url in
                    addDroppedFolder(url)
                }
                .allowsHitTesting(isDroppingFolder)
            }
            .overlay {
                if isDroppingFolder {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(style: StrokeStyle(lineWidth: 3, dash: [8, 4]))
                        .foregroundStyle(Color.accentColor)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        .overlay {
                            VStack(spacing: 8) {
                                Image(systemName: "folder.badge.plus")
                                    .font(.app(size: 40))
                                    .foregroundStyle(Color.accentColor)
                                Text("Drop to add project")
                                    .font(.app(.title3, weight: .medium))
                                    .foregroundStyle(.primary)
                            }
                        }
                        .padding(20)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isDroppingFolder)
            .overlay {
                if let card = store.state.selectedCard,
                   let sessionName = card.link.tmuxLink?.sessionName {
                    ImageDropZone(isTargeted: $isDroppingImage, onDrop: { imageData in
                        // With a conversation open, the image goes into its composer.
                        if let conversationId = store.state.openConversations[card.id] {
                            ConversationDrafts.shared.addImage(imageData, cardId: card.id, conversationId: conversationId)
                            return
                        }
                        // Another master runs the card: the image goes to its session there.
                        if AppComposition.shared.engine.sendDroppedImage(cardId: card.id, png: imageData) { return }
                        if let rushId = RushSessionName.rushId(fromName: sessionName) {
                            var image = ImageAttachment(data: imageData)
                            Task {
                                guard let path = try? image.saveToTemp() else { return }
                                try? await self.tmuxAdapter.rush(forSession: sessionName).send(id: rushId, text: "", imagePaths: [path])
                            }
                            return
                        }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setData(imageData, forType: .png)
                        Task {
                            try? await self.tmuxAdapter.sendBracketedPaste(to: sessionName)
                            // Send Enter after image paste so Claude processes it
                            let _ = try? await ShellCommand.run(
                                ShellCommand.findExecutable("tmux") ?? "tmux",
                                arguments: ["send-keys", "-t", sessionName, "Enter"]
                            )
                        }
                    }, onFileDrop: { urls in
                        dropFiles(urls, card: card, sessionName: sessionName)
                    })
                    .allowsHitTesting(isDroppingImage)
                } else {
                    // No terminal open — don't show image drop zone
                    Color.clear
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isDroppingImage)
    }

    /// Files dropped on a card that are not images. They attach to the
    /// composer that shows: an open conversation's, else Main's in chat
    /// view. In the terminal each goes where the assistant runs and its path
    /// is typed, as a file dropped on a terminal is.
    private func dropFiles(_ urls: [URL], card: KanbanCodeCard, sessionName: String) {
        let drafts = PromptFileDrafts.shared
        if let conversationId = store.state.openConversations[card.id] {
            drafts.add(urls, cardId: card.id, key: PromptFileDrafts.conversationKey(cardId: card.id, conversationId: conversationId))
            return
        }
        if UserDefaults.standard.bool(forKey: "preferChatView") {
            drafts.add(urls, cardId: card.id, key: PromptFileDrafts.mainKey(cardId: card.id))
            return
        }
        let engine = AppComposition.shared.engine
        Task { @MainActor in
            for url in urls {
                do {
                    let path = try await engine.attachPromptFile(cardId: card.id, fileURL: url)
                    TerminalCache.shared.terminal(for: sessionName, frame: .zero)
                        .sendBracketedPaste(text: Self.shellQuotedPath(path) + " ")
                } catch {
                    let message = "Could not attach \(url.lastPathComponent): \(error.localizedDescription)"
                    KanbanCodeLog.warn("terminal", message)
                    store.dispatch(.setError(message))
                }
            }
        }
    }

    /// A path as a dropped file types it: spaces and quotes escaped.
    static func shellQuotedPath(_ path: String) -> String {
        var out = ""
        for ch in path {
            if " '\"\\()&;|<>$`!*?[]{}#~".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private var boardWithSheets: some View {
        boardWithOverlays
            .sheet(isPresented: $showNewTask) {
                NewTaskDialog(
                    isPresented: $showNewTask,
                    projects: store.state.configuredProjects,
                    defaultProjectPath: store.state.selectedProjectPath,
                    globalRemoteSettings: store.state.globalRemoteSettings,
                    remoteOptions: remoteLaunchOptions(cardId: nil),
                    enabledAssistants: assistantRegistry.available,
                    onCreate: { prompt, projectPath, title, startImmediately, images in
                        createManualTask(prompt: prompt, projectPath: projectPath, title: title, startImmediately: startImmediately, images: images)
                    },
                    onCreateAndLaunch: { prompt, projectPath, title, createWorktree, runRemotely, skipPermissions, commandOverride, images, assistant, apiServiceId, runtime in
                        createManualTaskAndLaunch(prompt: prompt, projectPath: projectPath, title: title, createWorktree: createWorktree, runRemotely: runRemotely, skipPermissions: skipPermissions, commandOverride: commandOverride, images: images, assistant: assistant, apiServiceId: apiServiceId, runtime: runtime)
                    },
                    onMachineChoice: { pendingMachineChoice = $0 }
                )
                .task { await refreshBoxdMachines() }
            }
            .sheet(isPresented: $showAddFromPath) {
                addFromPathSheet
            }
            .sheet(isPresented: $showCreateChannel) {
                CreateChannelDialog(isPresented: $showCreateChannel) { name in
                    store.dispatch(.createChannel(name: name))
                }
            }
            .sheet(item: Binding(
                get: { renameChannelName.map { RenameTarget(name: $0) } },
                set: { renameChannelName = $0?.name }
            )) { target in
                RenameChannelDialog(
                    isPresented: Binding(
                        get: { renameChannelName != nil },
                        set: { if !$0 { renameChannelName = nil } }
                    ),
                    currentName: target.name
                ) { newName in
                    store.dispatch(.renameChannel(old: target.name, new: newName))
                }
            }
            .sheet(item: $launchConfig) { config in
                LaunchConfirmationDialog(
                    cardId: config.cardId,
                    projectPath: config.projectPath,
                    initialPrompt: config.prompt,
                    worktreeName: config.worktreeName,
                    hasExistingWorktree: config.hasExistingWorktree,
                    isGitRepo: config.isGitRepo,
                    hasRemoteConfig: config.hasRemoteConfig,
                    remoteHost: config.remoteHost,
                    remoteOptions: remoteLaunchOptions(cardId: config.cardId),
                    isResume: config.isResume,
                    sessionId: config.sessionId,
                    promptImagePaths: config.promptImagePaths,
                    assistant: config.assistant,
                    initialServiceId: config.apiServiceId,
                    modelOverride: config.modelOverride,
                    isPresented: Binding(
                        get: { launchConfig != nil },
                        set: { if !$0 { launchConfig = nil } }
                    ),
                    onLaunch: { editedPrompt, createWorktree, worktreeBranch, runRemotely, skipPermissions, commandOverride, images, selectedServiceId in
                        let machineChoice = pendingMachineChoice
                        pendingMachineChoice = nil
                        if config.isResume, let target = engine.movePick(
                            forForeignCard: config.cardId, runRemotely: runRemotely, machineChoice: machineChoice) {
                            engine.moveCardReporting(config.cardId, to: target)
                        } else if config.isResume {
                            executeResume(cardId: config.cardId, runRemotely: runRemotely, skipPermissions: skipPermissions, commandOverride: commandOverride, assistant: config.assistant, serviceIdOverride: selectedServiceId, modelOverride: config.modelOverride, machineChoice: machineChoice)
                        } else {
                            let wtName: String? = createWorktree ? (worktreeBranch ?? config.worktreeName ?? "") : nil
                            executeLaunch(cardId: config.cardId, prompt: editedPrompt, projectPath: config.projectPath, worktreeName: wtName, runRemotely: runRemotely, skipPermissions: skipPermissions, commandOverride: commandOverride, images: images, assistant: config.assistant, serviceIdOverride: selectedServiceId, modelOverride: config.modelOverride, machineChoice: machineChoice)
                        }
                    },
                    onMachineChoice: { pendingMachineChoice = $0 },
                    onRemoveMachine: {
                        launchConfig = nil
                        presentDialog(.confirmDestroyMachine(cardId: config.cardId))
                    }
                )
                .task { await refreshBoxdMachines() }
            }
            .sheet(isPresented: $showOnboarding) {
                OnboardingWizard(
                    settingsStore: settingsStore,
                    onComplete: {
                        showOnboarding = false
                        NotificationCenter.default.post(name: .kanbanCodeSettingsChanged, object: nil)
                    }
                )
            }
            .sheet(isPresented: Binding(
                get: { renamingCardId != nil },
                set: { if !$0 { renamingCardId = nil } }
            )) {
                if let cardId = renamingCardId, let card = store.state.cards.first(where: { $0.id == cardId }) {
                    RenameSessionDialog(
                        currentName: card.link.name ?? card.displayTitle,
                        isPresented: Binding(get: { renamingCardId != nil }, set: { if !$0 { renamingCardId = nil } }),
                        onRename: { name in store.dispatch(.renameCard(cardId: cardId, name: name)) }
                    )
                }
            }
            .modifier(AttentionDetailPresenter(store: store))
            .modifier(ArchivedConversationsPresenter(store: store))
            .sheet(isPresented: $showProcessManager) {
                ProcessManagerView(
                    store: store,
                    isPresented: $showProcessManager,
                    onSelectCard: { cardId, terminalSession in
                        store.dispatch(.selectCard(cardId: cardId))
                        pendingTerminalSession = terminalSession
                        shouldFocusTerminal = true
                    }
                )
            }
            .sheet(item: $subagentManagerTarget) { target in
                SubagentManagerView(
                    store: store,
                    parentId: target.parentId,
                    onOpen: { cardId in
                        subagentManagerTarget = nil
                        store.dispatch(.selectCard(cardId: cardId))
                    },
                    onResume: { cardId in
                        guard var link = store.state.links[cardId] else { return }
                        link.manuallyArchived = false
                        link.column = .inProgress
                        store.dispatch(.createManualTask(link))
                        executeResume(
                            cardId: cardId,
                            runRemotely: link.isRemote,
                            commandOverride: nil,
                            assistant: link.effectiveAssistant,
                            serviceIdOverride: link.apiServiceId,
                            modelOverride: link.modelOverride,
                            focusCard: false
                        )
                    },
                    onArchive: { cardId in store.dispatch(.archiveCard(cardId: cardId)) }
                )
            }
            .popover(isPresented: Binding(
                get: { showAddLinkCardId != nil },
                set: { if !$0 { showAddLinkCardId = nil } }
            )) {
                if let cardId = showAddLinkCardId {
                    AddLinkPopover(
                        onAddBranch: { branch in
                            store.dispatch(.addBranchToCard(cardId: cardId, branch: branch))
                            showAddLinkCardId = nil
                        },
                        onAddIssue: { number in
                            store.dispatch(.addIssueLinkToCard(cardId: cardId, issueNumber: number))
                            showAddLinkCardId = nil
                        },
                        onAddPR: { number in
                            store.dispatch(.addPRToCard(cardId: cardId, prNumber: number))
                            showAddLinkCardId = nil
                        }
                    )
                }
            }
    }

    // MARK: - Global Dialog

    private var dialogTitle: String {
        switch activeDialog {
        case .none: return ""
        case .confirmDelete: return "Delete Card"
        case .confirmArchive: return "Archive Card?"
        case .confirmFork: return "Fork Session?"
        case .confirmCheckpoint: return "Restore to this point?"
        case .confirmWorktreeCleanup: return "Cleanup Worktree?"
        case .confirmMoveToProject: return "Move to Project?"
        case .confirmMoveToFolder: return "Move to Folder?"
        case .confirmMigration: return "Migrate Session?"
        case .confirmTrimSession: return "Trim Session History?"
        case .remoteWorktreeCleanup: return "Remote Worktree"
        case .confirmDeleteChannel(let name): return "Delete #\(name)?"
        case .confirmArchiveWithMachine: return "Archive and destroy machine?"
        case .confirmDestroyMachine: return "Destroy machine?"
        }
    }

    private func remoteMachineName(cardId: String) -> String {
        store.state.links[cardId]?.remote?.machineName ?? "the boxd machine"
    }

    /// Archiving a card with a boxd machine destroys the machine, so the
    /// dialog says so.
    private func presentArchiveDialog(cardId: String) {
        if store.state.runsOnDisposableMachine(cardId) {
            presentDialog(.confirmArchiveWithMachine(cardId: cardId))
        } else {
            presentDialog(.confirmArchive(cardId: cardId))
        }
    }

    @ViewBuilder
    private var dialogButtons: some View {
        switch activeDialog {
        case .none: EmptyView()
        case .confirmDelete(let cardId):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Delete", role: .destructive) {
                let card = store.state.cards.first(where: { $0.id == cardId })
                let nextId = cardIdAfterDeletion(cardId)
                store.dispatch(.deleteCard(cardId: cardId))
                dismissDialog()
                if let nextId { store.dispatch(.selectCard(cardId: nextId)) }
                offerWorktreeCleanupIfNeeded(card: card)
            }
        case .confirmArchive(let cardId):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button(archiveButtonTitle(cardId: cardId), role: .destructive) {
                let card = store.state.cards.first(where: { $0.id == cardId })
                store.dispatch(.archiveCard(cardId: cardId))
                dismissDialog()
                offerWorktreeCleanupIfNeeded(card: card)
            }
            // Return archives, so the shortcut is a two-key action rather than
            // a keystroke followed by a trip to the mouse.
            .keyboardShortcut(.defaultAction)
        case .confirmArchiveWithMachine(let cardId):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Archive & Destroy Machine", role: .destructive) {
                let card = store.state.cards.first(where: { $0.id == cardId })
                store.dispatch(.archiveCard(cardId: cardId))
                dismissDialog()
                offerWorktreeCleanupIfNeeded(card: card)
            }
            .keyboardShortcut(.defaultAction)
        case .confirmDestroyMachine(let cardId):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Destroy Machine", role: .destructive) {
                store.dispatch(.destroyRemoteMachine(cardId: cardId))
                dismissDialog()
            }
            .keyboardShortcut(.defaultAction)
        case .confirmFork(let cardId):
            Button("Cancel", role: .cancel) { dismissDialog() }
            if store.state.cards.first(where: { $0.id == cardId })?.link.worktreeLink != nil {
                Button("Fork (same worktree)") {
                    forkCard(cardId: cardId, keepWorktree: true)
                    dismissDialog()
                }
            }
            Button("Fork (project root)") {
                forkCard(cardId: cardId)
                dismissDialog()
            }
        case .confirmCheckpoint(let cardId, _, let turnLineNumber):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Restore", role: .destructive) {
                Task { await performCheckpoint(cardId: cardId, turnLineNumber: turnLineNumber) }
                dismissDialog()
            }
        case .confirmWorktreeCleanup(let cardId):
            Button("Keep Worktree", role: .cancel) { dismissDialog() }
            Button("Remove Worktree", role: .destructive) {
                Task { await cleanupWorktree(cardId: cardId) }
                dismissDialog()
            }
            .keyboardShortcut(.defaultAction)
        case .confirmMoveToProject(let cardId, let projectPath, _):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Move") {
                store.dispatch(.moveCardToProject(cardId: cardId, projectPath: projectPath))
                dismissDialog()
            }
        case .confirmMoveToFolder(let cardId, let folderPath, let parentProjectPath, _):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Move") {
                store.dispatch(.moveCardToFolder(cardId: cardId, folderPath: folderPath, parentProjectPath: parentProjectPath))
                dismissDialog()
            }
        case .confirmMigration(let cardId, let targetAssistant, _):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Full History") {
                Task { await executeMigration(cardId: cardId, targetAssistant: targetAssistant, recentTurnLimit: nil) }
                dismissDialog()
            }
            Button("Last 500 Messages") {
                Task { await executeMigration(cardId: cardId, targetAssistant: targetAssistant, recentTurnLimit: 500) }
                dismissDialog()
            }
            Button("Last 250 Messages") {
                Task { await executeMigration(cardId: cardId, targetAssistant: targetAssistant, recentTurnLimit: 250) }
                dismissDialog()
            }
            Button("Last 100 Messages") {
                Task { await executeMigration(cardId: cardId, targetAssistant: targetAssistant, recentTurnLimit: 100) }
                dismissDialog()
            }
        case .confirmTrimSession(let cardId):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Last 500 Messages") {
                Task { await executeTrimSession(cardId: cardId, recentTurnLimit: 500) }
                dismissDialog()
            }
            Button("Last 250 Messages") {
                Task { await executeTrimSession(cardId: cardId, recentTurnLimit: 250) }
                dismissDialog()
            }
            Button("Last 100 Messages", role: .destructive) {
                Task { await executeTrimSession(cardId: cardId, recentTurnLimit: 100) }
                dismissDialog()
            }
        case .remoteWorktreeCleanup(let cardId, _, let localPath, _):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Cleanup Local Copy", role: .destructive) {
                Task { await executeLocalWorktreeCleanup(cardId: cardId, localPath: localPath) }
                dismissDialog()
            }
        case .confirmDeleteChannel(let name):
            Button("Cancel", role: .cancel) { dismissDialog() }
            Button("Delete #\(name)", role: .destructive) {
                store.dispatch(.deleteChannel(name: name))
                dismissDialog()
            }
        }
    }

    @ViewBuilder
    private var dialogMessage: some View {
        switch activeDialog {
        case .none: EmptyView()
        case .confirmDelete(let cardId):
            let descendantCount = subagentCount(for: cardId)
            let machineNote = store.state.links[cardId]?.remote?.mode == .boxd
                ? " The boxd machine \(remoteMachineName(cardId: cardId)) is destroyed too."
                : ""
            if descendantCount > 0 {
                Text("This will permanently delete this card, its data, and \(descendantCount) subagent\(descendantCount == 1 ? "" : "s").\(machineNote)")
            } else {
                Text("This will permanently delete this card and its data.\(machineNote)")
            }
        case .confirmArchive(let cardId):
            if hasRunningTerminals(cardId: cardId) {
                Text("This card has running terminals. Archiving will kill them.")
            } else {
                Text("This takes the card off the board. You can find it again under all sessions.")
            }
        case .confirmFork(let cardId):
            if store.state.cards.first(where: { $0.id == cardId })?.link.worktreeLink != nil {
                Text("This creates a duplicate session you can resume independently. Do you want the forked session to continue from the same worktree or from the project root?")
            } else {
                Text("This creates a duplicate session you can resume independently.")
            }
        case .confirmCheckpoint: Text("Everything after this point will be removed. A .bkp backup will be created.")
        case .confirmWorktreeCleanup(let cardId):
            if let machine = worktreeMachineName(cardId: cardId) {
                Text("This card has a worktree on \(machine). Do you want to remove it there?")
            } else {
                Text("This card has a worktree. Do you want to remove it?")
            }
        case .confirmMoveToProject(_, _, let name): Text("Move this card to \(name)?")
        case .confirmMoveToFolder(_, let folderPath, let parentProjectPath, let displayName):
            let relative = folderPath.hasPrefix(parentProjectPath + "/")
                ? String(folderPath.dropFirst(parentProjectPath.count + 1)) : folderPath
            if folderPath != parentProjectPath {
                Text("Move session to \(relative) (under \(displayName))?")
            } else {
                Text("Move session to \(displayName)?")
            }
        case .confirmMigration(let cardId, let targetAssistant, _):
            let card = store.state.cards.first(where: { $0.id == cardId })
            let source = card?.link.effectiveAssistant.displayName ?? "current assistant"
            Text("Migrate from \(source) to \(targetAssistant.displayName)? Choose full history or keep only recent messages to fit smaller context windows. The source file is kept as a .bak backup.")
        case .confirmTrimSession:
            Text("Rewrite this session with only the most recent messages. The current session file is kept as a .bak backup, and any running terminal for this card will be restarted from the trimmed session.")
        case .remoteWorktreeCleanup(_, _, _, let errorMessage): Text(errorMessage)
        case .confirmDeleteChannel(let name):
            Text("This removes the channel and its membership metadata. Messages in \(name).jsonl are left on disk so you can recover them manually if needed.")
        case .confirmArchiveWithMachine(let cardId):
            Text("Are you sure? This destroys the boxd machine \(remoteMachineName(cardId: cardId)) and everything on it that was not pushed. The conversation stays on this Mac.")
        case .confirmDestroyMachine(let cardId):
            Text("Destroy the boxd machine \(remoteMachineName(cardId: cardId))? Files on the machine that were not pushed are lost. The conversation stays on this Mac and can continue locally.")
        }
    }

    /// Whether archiving this card would take terminals down with it. The
    /// dialog is reached from the keyboard now, so it also has to speak for a
    /// card that has nothing running.
    private func hasRunningTerminals(cardId: String) -> Bool {
        store.state.links[cardId]?.tmuxLink != nil
    }

    private func archiveButtonTitle(cardId: String) -> String {
        hasRunningTerminals(cardId: cardId) ? "Archive & Kill Terminals" : "Archive"
    }

    /// Offer worktree cleanup after archive/delete if applicable.
    private func offerWorktreeCleanupIfNeeded(card: KanbanCodeCard?) {
        guard let card, let wt = card.link.worktreeLink,
              !wt.path.isEmpty, wt.path.contains("/.claude/worktrees/"),
              canCleanupWorktree(cardId: card.id, branch: wt.branch, manuallyArchived: true) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            presentDialog(.confirmWorktreeCleanup(cardId: card.id))
        }
    }

    func presentDialog(_ dialog: DialogState) {
        activeDialog = dialog
    }

    /// What the launch dialogs need for the remote row, in the active mode.
    func remoteLaunchOptions(cardId: String?) -> RemoteLaunchOptions {
        let link = cardId.flatMap { store.state.links[$0] }
        let machine = link?.remote?.mode == .boxd ? link?.remote?.machineName : nil
        return RemoteLaunchOptions(
            mode: store.state.remoteMode,
            mutagen: store.state.globalRemoteSettings,
            boxd: store.state.remoteMode.runsOnMachines ? (store.state.boxdSettings ?? BoxdSettings()) : nil,
            cardMachine: machine,
            ownerMachine: cardId.flatMap { store.state.ownerMachineChoice(cardId: $0) },
            cardMachineState: machine.flatMap { store.state.remoteMachineStates[$0] }
                ?? link?.remote?.pausedReason.map { RemoteMachineState.paused($0) },
            // Only a card that has run before has a last run to follow.
            lastRunRemote: link?.sessionLink != nil ? link?.isRemote : nil,
            availableMachines: boxdMachineNames,
            boxdAvailable: boxdAvailable,
            machines: store.state.machineChoices
        )
    }

    /// Refreshes the machine list shown in the launch dialogs.
    func refreshBoxdMachines() async {
        guard store.state.remoteMode == .boxd else { return }
        let adapter = BoxdCliAdapter()
        boxdAvailable = await adapter.isAvailable()
        AppServices.boxdAvailable = boxdAvailable
        guard boxdAvailable else { return }
        if let machines = try? await adapter.listMachines() {
            boxdMachineNames = machines
                .filter { $0.status != .destroyed }
                .map(\.name)
                .sorted()
            AppServices.boxdMachineNames = boxdMachineNames
        }
    }

    func dismissDialog() {
        activeDialog = .none
    }

    private func presentForkDialog(cardId: String) {
        presentDialog(.confirmFork(cardId: cardId))
    }

    private var boardWithAlerts: some View {
        boardWithSheets
            .alert(
                "Remote Worktree",
                isPresented: Binding(
                    get: { pendingWorktreeCleanup != nil },
                    set: { if !$0 { pendingWorktreeCleanup = nil } }
                )
            ) {
                Button("Cleanup Local Copy", role: .destructive) {
                    if let info = pendingWorktreeCleanup {
                        Task { await executeLocalWorktreeCleanup(info) }
                    }
                    pendingWorktreeCleanup = nil
                }
                Button("Cancel", role: .cancel) {
                    pendingWorktreeCleanup = nil
                }
            } message: {
                if let info = pendingWorktreeCleanup {
                    Text("The worktree path is on a remote machine:\n\n\(info.remotePath)\n\nThis will SSH to the remote to run git worktree remove, then delete the local synced copy at:\n\n\(info.localPath)")
                }
            }
            // Local confirmation dialog state avoids invalidating the observed board store.
            .alert(
                dialogTitle,
                isPresented: Binding(
                    get: { activeDialog != .none },
                    set: { if !$0 { dismissDialog() } }
                )
            ) {
                dialogButtons
            } message: {
                dialogMessage
            }
    }

    private var boardWithPresence: some View {
        boardWithAlerts
            .onChange(of: detailTab, initial: true) { reportPresenceTab() }
    }

    private var boardWithHandlers: some View {
        boardWithPresence
            .task {
                (NSApp.delegate as? AppDelegate)?.register(channelShareController: shareController)
                // Show onboarding wizard on first launch
                if let settings = try? await settingsStore.read(), !settings.hasCompletedOnboarding {
                    showOnboarding = true
                }
                applyAppearance()
                try? RemoteShellManager.deploy()
                // Restore persisted project selection
                if !selectedProjectPersisted.isEmpty {
                    let settings = try? await settingsStore.read()
                    let validPaths = Set(settings?.projects.map(\.path) ?? [])
                    if validPaths.contains(selectedProjectPersisted) {
                        store.dispatch(.setSelectedProject(selectedProjectPersisted))
                    } else {
                        selectedProjectPersisted = ""
                    }
                }
                // Register TerminalCache relay for KanbanCodeCore effects
                TerminalCacheRelay.removeHandler = { name in
                    TerminalCache.shared.remove(name)
                }
                BrowserTabCacheRelay.removeAllHandler = { cardId in
                    BrowserTabCache.shared.removeAllForCard(cardId)
                }
                registerMemoryDiagnosticsProviders()
                // A release can need a hook event the installed settings do
                // not call yet, and something else can rewrite the settings
                // without the Kanban hooks: what is missing goes back now
                // and every few minutes.
                Self.restoreMissingHooks()
                Task.detached { await Self.keepHooksInPlace() }
                // The deployed script can lag the release the same way.
                if HookManager.refreshHookScript() {
                    KanbanCodeLog.info("hooks", "hook script refreshed to current release")
                }
                // LangWatch, when set up here, tags each turn with its conversation.
                if LangWatchAttributeProvider.install() {
                    KanbanCodeLog.info("hooks", "LangWatch attribute provider written")
                }
                VaultHook.installWhereHooked()
                PermissionHook.installWhereHooked()
                systemTray.setup(store: store)
                await store.loadSettingsAndCache()
                // Remote cards route their tmux names to their machines before
                // the first reconcile, so the liveness scan does not clear them.
                let remoteLinks = store.state.links.values.filter { $0.remote != nil && $0.isRemote }
                let supervisor = boxdSupervisor
                let sweepsMachines = store.state.remoteMode == .boxd
                Task.detached {
                    if !remoteLinks.isEmpty {
                        await supervisor.restore(links: Array(remoteLinks))
                    } else {
                        await supervisor.restore(links: [])
                    }
                    // Machines left behind by a failed launch or a killed app
                    // are stopped or destroyed once the known ones are back.
                    if sweepsMachines {
                        let report = await supervisor.sweepIfPossible()
                        if !report.destroyed.isEmpty || !report.stopped.isEmpty {
                            KanbanCodeLog.info("boxd", "startup sweep: destroyed \(report.destroyed), stopped \(report.stopped)")
                        }
                    }
                }
                await store.reconcile()
                systemTray.update()
                orchestrator.start()
            }
            .task(id: "hook-watcher") {
                await watchHookEvents(path: hookEventsPath)
            }
            .task(id: "settings-watcher") {
                await watchSettingsFile(path: settingsFilePath)
            }
            .task(id: "refresh-timer") {
                // Adaptive: 3s when active, 10s when backgrounded
                await engine.runReconcileLoop(
                    interval: { [store] in store.appIsActive ? .seconds(3) : .seconds(10) },
                    afterPass: { [systemTray] in systemTray.update() }
                )
            }
            .task(id: "channels-bootstrap") {
                // Initial load + start the file-system watcher (no polling).
                store.dispatch(.refreshChannels)
                store.dispatch(.refreshChannelReadState)
                store.dispatch(.loadDrafts)
                channelsWatcher.start()
                // Load one-shot: the watcher will push changes from here on.
                for ch in store.state.channels {
                    store.dispatch(.refreshChannelMessages(channelName: ch.name))
                }
            }
            .task(id: "self-compact-monitor") {
                await engine.runSelfCompactMonitor()
            }
            .task(id: "subagent-command-bootstrap") {
                await engine.monitorSubagentCommands()
            }
            .task(id: "session-model-monitor") {
                await engine.runSessionModelMonitor()
            }
            .task(id: "rush-token-monitor") {
                await engine.runRushTokenMonitor()
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeChannelsChanged).receive(on: RunLoop.main)) { _ in
                store.dispatch(.refreshChannels)
                channelsWatcher.syncChannelLogs(store.state.channels.map(\.name))
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeChannelMessagesChanged).receive(on: RunLoop.main)) { note in
                if let name = note.userInfo?["channelName"] as? String {
                    store.dispatch(.refreshChannelMessages(channelName: name))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeDMLogsChanged).receive(on: RunLoop.main)) { _ in
                if let other = store.state.selectedDMParticipant {
                    store.dispatch(.refreshDMMessages(other: other))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeReadStateChanged).receive(on: RunLoop.main)) { _ in
                store.dispatch(.refreshChannelReadState)
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeSelectChannel).receive(on: RunLoop.main)) { note in
                if let name = note.userInfo?["channelName"] as? String {
                    store.dispatch(.selectChannel(name: name))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeSelectDM).receive(on: RunLoop.main)) { note in
                if let handle = note.userInfo?["dmHandle"] as? String {
                    // Look up the card for this handle in any channel's membership.
                    var cardId: String?
                    for ch in store.state.channels {
                        if let m = ch.members.first(where: { $0.handle == handle }), let cid = m.cardId {
                            cardId = cid
                            break
                        }
                    }
                    let other = ChannelParticipant(cardId: cardId, handle: handle)
                    store.dispatch(.selectDM(other: other))
                }
            }
            .onAppear { installKeyMonitor() }
            .onDisappear {
                if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                keyMonitor = nil
                channelsWatcher.stop()
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeToggleSearch).receive(on: RunLoop.main)) { _ in
                if showSearch { closePalette() } else { openPalette() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeNewTask).receive(on: RunLoop.main)) { _ in
                presentNewTask()
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeHookEvent).receive(on: RunLoop.main)) { _ in
                Task {
                    await orchestrator.processHookEvents()
                    await store.refreshActivity()
                    systemTray.update()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeSelectCard).receive(on: RunLoop.main)) { notification in
                if let cardId = notification.userInfo?["cardId"] as? String {
                    store.dispatch(.selectCard(cardId: cardId))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeOpenProject).receive(on: RunLoop.main)) { notification in
                if let path = notification.userInfo?["path"] as? String {
                    openOrCreateProject(path: path)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeCLICommand).receive(on: RunLoop.main)) { notification in
                if let requestId = notification.userInfo?["requestId"] as? String {
                    Task { await engine.processSubagentCommand(id: requestId) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeAddLink).receive(on: RunLoop.main)) { notification in
                if let cardId = notification.userInfo?["cardId"] as? String {
                    showAddLinkCardId = cardId
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kanbanCodeSettingsChanged).receive(on: RunLoop.main)) { _ in
                Task {
                    await store.loadSettingsAndCache()
                    await store.reconcile()
                    applyAppearance()
                    // Update registry for enabled/disabled assistants
                    if let settings = try? await settingsStore.read() {
                        updateRegisteredAssistants(settings.enabledAssistants)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: RunLoop.main)) { _ in
                store.appIsActive = true
                store.dispatch(.setAppFrontmost(true))
                Task {
                    await store.reconcile()
                    systemTray.update()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification).receive(on: RunLoop.main)) { _ in
                store.appIsActive = false
                store.dispatch(.setAppFrontmost(false))
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification).receive(on: RunLoop.main)) { _ in
                // Stop periodic work for the night: dark wakes fire the refresh
                // timer every few minutes and each pass spawns gh subprocesses.
                // The boxd machines keep working: their sessions run there,
                // not here, and each carries a watchdog that parks it when its
                // sessions go quiet. The bridges drop with the network and
                // come back through the reconnect path after wake.
                store.isSystemSleeping = true
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).receive(on: RunLoop.main)) { _ in
                store.isSystemSleeping = false
                Task {
                    // Let the network come back before the first pass — the
                    // reconcile clears dead tmux links and refreshes activity.
                    try? await Task.sleep(for: .seconds(2))
                    await store.reconcile()
                    systemTray.update()
                }
            }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            sidebarContent
                // macOS 15 only honours this on the column, macOS 26 on the split view below.
                // The width must come last, or macOS 15 ignores it.
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 720)
        } detail: {
        boardWithHandlers
            .toolbar {
                // Use tested ToolbarVisibility model to drive all conditions
                let tbVis = ToolbarVisibility(
                    isExpandedDetail: isExpandedDetail,
                    showBoardInExpanded: showBoardInExpanded,
                    hasSelectedCard: store.state.selectedCardId != nil
                )

                if tbVis.showBoardControls {
                    ToolbarItemGroup(placement: .navigation) {
                        Button { presentNewTask() } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .help("New task (⌘N)")

                        Button { showCreateChannel = true } label: {
                            Image(systemName: "number")
                        }
                        .help("New chat channel")

                        hideAgentCardsButton

                        Button { Task { await store.reconcile() } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(store.state.isLoading)
                        .help("Refresh sessions")

                        Button {
                            appearanceMode = appearanceMode.next
                            applyAppearance()
                        } label: {
                            Image(systemName: appearanceMode.icon)
                        }
                        .help(appearanceMode.helpText)
                    }

                }

                ToolbarItem(placement: .navigation) {
                    if isExpandedDetail {
                        navigationHistoryControls
                    }
                }

                ToolbarItem(placement: .navigation) {
                    projectSelectorMenu
                }

                if tbVis.showViewModePicker {
                    ToolbarItem(placement: .navigation) {
                        viewModePicker
                    }
                }

                ToolbarItem(placement: .navigation) {
                    if store.state.remoteMode.runsOnMachines {
                        if !store.state.remoteMachineStates.isEmpty {
                            boxdStatusView
                        }
                    } else if currentProjectHasRemote {
                        syncStatusView
                    }
                }

                if tbVis.showExpandedCardInfo, let card = store.state.selectedCard {
                    // Pull requests sit with the title on the left. Only a few
                    // show as pills, the rest live in a "+N" menu: the split
                    // never depends on the toolbar width, so the toolbar has
                    // no measure and re-layout loop and no squeezed pills.
                    let prLayout = PRToolbarLayout(prLinks: card.link.prLinks)

                    ToolbarItemGroup(placement: .navigation) {
                        // The tabs of the card live in the "..." menu: a
                        // picker here pushed the title and the pull request
                        // buttons into the overflow of the toolbar.
                        HStack {
                            Text("⠀⠀" + card.displayTitle)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 480)
                                .layoutPriority(-1)

                            if card.link.cardLabel == .session {
                                Text(card.relativeTime)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .fixedSize()
                            }

                            ForEach(prLayout.pills, id: \.number) { pr in
                                PRToolbarButton(pr: pr, projectPath: card.link.projectPath)
                                    .fixedSize()
                            }

                            if !prLayout.overflow.isEmpty {
                                PRToolbarOverflowMenu(prs: prLayout.overflow, projectPath: card.link.projectPath)
                                    .fixedSize()
                            }
                        }
                    }

                    if #available(macOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .primaryAction)
                    }

                    ToolbarItem(placement: .primaryAction) {
                        if let path = card.link.worktreeLink?.path ?? card.link.projectPath {
                            Button {
                                EditorDiscovery.open(path: path, bundleId: editorBundleId)
                            } label: {
                                Image(systemName: "chevron.left.forwardslash.chevron.right")
                            }
                            .help("Open in Editor")
                        }
                    }

                    ToolbarItem(placement: .primaryAction) {
                        if let card = store.state.selectedCard {
                            expandedActionsMenu(for: card)
                        }
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Button { if showSearch { closePalette() } else { openPalette() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                            Text("Search")
                            Text("⌘P")
                                .font(.app(.caption))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                        }
                        .padding(.horizontal, 4)
                    }
                    .help("Search sessions (⌘K / ⌘P)")
                }

                if tbVis.showInspectorToggle {
                    if #available(macOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .primaryAction)
                    }

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            if store.state.selectedCardId != nil {
                                store.dispatch(.selectCard(cardId: nil))
                            }
                        } label: {
                            Image(systemName: "sidebar.right")
                        }
                        .disabled(store.state.selectedCardId == nil)
                        .opacity(store.state.selectedCardId != nil ? 1.0 : 0.3)
                        .help("Toggle session details")
                    }
                }
            }
            .background { shortcutButtons }
        } // detail
        .toolbar(removing: .sidebarToggle)
        .onChange(of: hidesAgentCards, initial: true) { _, hides in
            store.dispatch(.setHidesAgentCards(hides))
        }
        .overlay {
            // Unanimated on purpose. The palette is a keyboard tool reached
            // dozens of times an hour, and a fade and scale on the way in is
            // time spent between asking for it and being able to type into it.
            ZStack {
                if showSearch {
                    paletteOverlay
                }
            }
        }
        // Over the window rather than inside the board, which is a column down
        // the left and would leave a message about the selected card sitting
        // nowhere near it.
        .overlay(alignment: .bottom) {
            if let notice = store.state.notice {
                NoticeBanner(notice: notice) { store.dispatch(.setError(nil)) }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.state.notice != nil)
        .id(uiTextSize) // Force full re-render when UI scale changes
    }

    @ViewBuilder
    private var paletteOverlay: some View {
        // A tap target rather than a scrim. Dimming meant compositing a
        // translucent layer over the whole window, board and terminals included,
        // for every frame of the open and close.
        Color.black.opacity(0.001)
            .ignoresSafeArea()
            .onTapGesture { closePalette() }

        SearchOverlay(
            isPresented: Binding(
                get: { showSearch },
                set: { if !$0 { closePalette() } }
            ),
            cards: store.state.cards.filter { !store.state.isExcludedFromGlobalView($0) },
            sessionStore: store.sessionStore,
            onSelectCard: { card in
                switchToProjectIfNeeded(for: card)
                store.dispatch(.selectCard(cardId: card.id))
            },
            onResumeCard: { card in
                switchToProjectIfNeeded(for: card)
                resumeCard(cardId: card.id)
            },
            onForkCard: { card in presentForkDialog(cardId: card.id) },
            onCheckpointCard: { card in
                switchToProjectIfNeeded(for: card)
                store.dispatch(.selectCard(cardId: card.id))
            },
            channels: store.state.channels,
            channelLastOpened: store.state.channelLastOpened,
            channelLastActivity: store.state.channels.reduce(into: [String: Date]()) { acc, ch in
                if let ts = store.state.channelMessages[ch.name]?.last?.ts { acc[ch.name] = ts }
            },
            onSelectChannel: { name in
                store.dispatch(.selectChannel(name: name))
            },
            conversations: store.state.conversations,
            onSelectConversation: { cardId, conversationId in
                if let card = store.state.cards.first(where: { $0.id == cardId }) {
                    switchToProjectIfNeeded(for: card)
                }
                ConversationActions.open(cardId: cardId, conversationId: conversationId)
            },
            commands: paletteCommands,
            initialQuery: searchInitialQuery,
            deepSearchTrigger: deepSearchTrigger
        )
        .padding(40)
    }

    /// Watch ~/.kanban-code/hook-events.jsonl for writes → post notification.
    private nonisolated func watchHookEvents(path: String) async {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }

        guard let fd = open(path, O_EVTONLY) as Int32?,
              fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend],
            queue: .global(qos: .userInitiated)
        )

        let events = AsyncStream<Void> { continuation in
            source.setEventHandler {
                continuation.yield()
            }
            source.setCancelHandler {
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                source.cancel()
            }
            source.resume()
        }

        KanbanCodeLog.info("watcher", "File watcher started for hook-events.jsonl")
        for await _ in events {
            KanbanCodeLog.info("watcher", "hook-events.jsonl changed")
            NotificationCenter.default.post(name: .kanbanCodeHookEvent, object: nil)
        }
        KanbanCodeLog.info("watcher", "File watcher loop exited (cancelled?)")

        close(fd)
    }

    /// Watch ~/.kanban-code/settings.json for changes → hot-reload.
    /// Only needed for external edits (e.g. manual file editing).
    /// In-app settings changes post `.kanbanCodeSettingsChanged` directly.
    private nonisolated func watchSettingsFile(path: String) async {
        guard FileManager.default.fileExists(atPath: path) else { return }

        guard let fd = open(path, O_EVTONLY) as Int32?,
              fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: .global(qos: .utility)
        )

        let events = AsyncStream<Void> { continuation in
            source.setEventHandler {
                continuation.yield()
            }
            source.setCancelHandler {
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                source.cancel()
            }
            source.resume()
        }

        for await _ in events {
            NotificationCenter.default.post(name: .kanbanCodeSettingsChanged, object: nil)
        }

        close(fd)
    }

    // MARK: - Navigation History

    private var canNavigateBack: Bool {
        navigationBackStack.contains(where: isNavigationTargetAvailable)
    }

    private var canNavigateForward: Bool {
        navigationForwardStack.contains(where: isNavigationTargetAvailable)
    }

    private var navigationHistoryControls: some View {
        HStack(spacing: 2) {
            Button {
                navigateBack()
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!canNavigateBack)
            .help("Back")

            Button {
                navigateForward()
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!canNavigateForward)
            .help("Forward")
        }
    }

    private func recordNavigationChange(from oldDrawer: Drawer, to newDrawer: Drawer) {
        if suppressNextNavigationRecord {
            suppressNextNavigationRecord = false
            return
        }

        let oldTarget = DrawerNavigationTarget(oldDrawer)
        let newTarget = DrawerNavigationTarget(newDrawer)
        guard oldTarget != newTarget else { return }

        if let oldTarget {
            navigationBackStack.append(oldTarget)
            if navigationBackStack.count > 100 {
                navigationBackStack.removeFirst(navigationBackStack.count - 100)
            }
        }
        navigationForwardStack.removeAll()
    }

    private func navigateBack() {
        while let target = navigationBackStack.popLast() {
            guard isNavigationTargetAvailable(target) else { continue }
            if let current = DrawerNavigationTarget(store.state.openDrawer) {
                navigationForwardStack.append(current)
            }
            applyNavigationTarget(target)
            return
        }
    }

    private func navigateForward() {
        while let target = navigationForwardStack.popLast() {
            guard isNavigationTargetAvailable(target) else { continue }
            if let current = DrawerNavigationTarget(store.state.openDrawer) {
                navigationBackStack.append(current)
            }
            applyNavigationTarget(target)
            return
        }
    }

    private func applyNavigationTarget(_ target: DrawerNavigationTarget) {
        guard DrawerNavigationTarget(store.state.openDrawer) != target else { return }
        suppressNextNavigationRecord = true

        switch target {
        case .card(let id):
            if let card = store.state.cards.first(where: { $0.id == id }) {
                switchToProjectIfNeeded(for: card)
            }
            store.dispatch(.selectCard(cardId: id))
        case .channel(let name):
            store.dispatch(.selectChannel(name: name))
            channelFocusRequestToken += 1
        case .dm(let participant):
            store.dispatch(.selectDM(other: participant))
        }
    }

    private func isNavigationTargetAvailable(_ target: DrawerNavigationTarget) -> Bool {
        switch target {
        case .card(let id):
            return store.state.links[id] != nil
        case .channel(let name):
            return store.state.channels.contains { $0.name == name }
        case .dm:
            return true
        }
    }

    // MARK: - Project Selector

    private var projectSelectorMenu: some View {
        let projectCounts = projectCardCounts
        let totalCount = store.state.links.count
        let selectedProjectPath = store.state.selectedProjectPath

        return Menu {
            Button {
                setSelectedProject(nil)
            } label: {
                HStack {
                    Text("All Projects")
                    Spacer()
                    Text("\(totalCount)")
                        .foregroundStyle(.secondary)
                        .font(.app(.caption))
                    if selectedProjectPath == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }

            let visibleProjects = store.state.configuredProjects.filter(\.visible)
            if !visibleProjects.isEmpty {
                Divider()
                ForEach(visibleProjects) { project in
                    Button {
                        setSelectedProject(project.path)
                    } label: {
                        HStack {
                            Text(project.name)
                            Spacer()
                            let count = projectCounts[project.path] ?? 0
                            if count > 0 {
                                Text("\(count)")
                                    .foregroundStyle(.secondary)
                                    .font(.app(.caption))
                            }
                            if selectedProjectPath == project.path {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            let discovered = store.state.discoveredProjectPaths
            if !discovered.isEmpty {
                Divider()
                Section("Discovered") {
                    ForEach(discovered.prefix(8), id: \.self) { path in
                        Button {
                            addDiscoveredProject(path: path)
                        } label: {
                            Label(
                                (path as NSString).lastPathComponent,
                                systemImage: "folder.badge.plus"
                            )
                        }
                    }
                }
            }

            Divider()

            Button("Add from folder...") {
                addProjectViaFolderPicker()
            }

            Button("Add from path...") {
                addFromPathText = ""
                showAddFromPath = true
            }

            Button("Process Manager...") {
                showProcessManager = true
            }

            SettingsLink {
                Text("Settings...")
            }
        } label: {
            Text(currentProjectName)
                .font(.app(.headline))
        }
    }

    // MARK: - Keyboard Shortcuts

    private var shortcutContext: AppShortcutContext {
        AppShortcutContext(from: store.state, terminalTabActive: detailTab == .terminal)
    }

    @ViewBuilder
    private var shortcutButtons: some View {
        // Always render all shortcut buttons — SwiftUI doesn't reliably
        // register/deregister .keyboardShortcut when views appear/disappear.
        // Instead, check isActive inside the action closure.

        // Palette open/close
        Button("") { if showSearch { closePalette() } else { openPalette() } }
            .keyboardShortcut(AppShortcut.openPaletteK.key, modifiers: AppShortcut.openPaletteK.modifiers)
            .hidden()
        Button("") { togglePinOnSelectedCard() }
            .keyboardShortcut(AppShortcut.togglePin.key, modifiers: AppShortcut.togglePin.modifiers)
            .hidden()
        Button("") { archiveSelectedCard() }
            .keyboardShortcut(AppShortcut.archiveCard.key, modifiers: AppShortcut.archiveCard.modifiers)
            .hidden()
        Button("") { if showSearch { closePalette() } else { openPalette(initialQuery: ">") } }
            .keyboardShortcut(AppShortcut.openCommandMode.key, modifiers: AppShortcut.openCommandMode.modifiers)
            .hidden()

        // Cmd+Enter — primary action: prompt queue, deep search, or resume ended session.
        // When the prompt editor is focused, forward to it for queue prompt.
        Button("") {
            if let textView = NSApp.keyWindow?.firstResponder as? SubmitTextView {
                textView.onCmdSubmit?()
                return
            }
            let ctx = shortcutContext
            if AppShortcut.deepSearch.isActive(in: ctx) {
                deepSearchTrigger.toggle()
            } else if AppShortcut.resumeAssistant.isActive(in: ctx),
                      let cardId = store.state.selectedCardId {
                resumeCardOrMachine(cardId: cardId)
            }
        }
        .keyboardShortcut(AppShortcut.resumeAssistant.key, modifiers: AppShortcut.resumeAssistant.modifiers)
        .hidden()

        // Cmd+Shift+Enter — toggle between kanban and expanded detail mode.
        Button("") {
            if AppShortcut.toggleExpanded.isActive(in: shortcutContext) {
                if isExpandedDetail {
                    isExpandedDetail = false
                    boardViewModeRaw = BoardViewMode.kanban.rawValue
                } else {
                    isExpandedDetail = true
                    boardViewModeRaw = BoardViewMode.list.rawValue
                }
            }
        }
        .keyboardShortcut(AppShortcut.toggleExpanded.key, modifiers: AppShortcut.toggleExpanded.modifiers)
        .hidden()

        // Cmd+B — toggle sidebar in expanded mode
        Button("") {
            if AppShortcut.toggleSidebar.isActive(in: shortcutContext) {
                showBoardInExpanded.toggle()
            }
        }
        .keyboardShortcut(AppShortcut.toggleSidebar.key, modifiers: AppShortcut.toggleSidebar.modifiers)
        .hidden()

        // Cmd+[ / Cmd+] — browser-style navigation in expanded mode
        Button("") {
            if AppShortcut.navigateBack.isActive(in: shortcutContext), canNavigateBack {
                navigateBack()
            }
        }
        .keyboardShortcut(AppShortcut.navigateBack.key, modifiers: AppShortcut.navigateBack.modifiers)
        .hidden()
        Button("") {
            if AppShortcut.navigateForward.isActive(in: shortcutContext), canNavigateForward {
                navigateForward()
            }
        }
        .keyboardShortcut(AppShortcut.navigateForward.key, modifiers: AppShortcut.navigateForward.modifiers)
        .hidden()

        // Cmd+T — new terminal tab (only when detail open on terminal tab)
        Button("") {
            if AppShortcut.newTerminal.isActive(in: shortcutContext),
               let cardId = store.state.selectedCardId {
                createExtraTerminal(cardId: cardId)
            }
        }
        .keyboardShortcut(AppShortcut.newTerminal.key, modifiers: AppShortcut.newTerminal.modifiers)
        .hidden()

        // Escape + prompt focused: send interrupt (Ctrl+C) to stop the assistant
        Button("") {
            guard AppShortcut.stopAssistant.isActive(in: shortcutContext) else { return }
            if let card = store.state.selectedCard, card.link.tmuxLink != nil {
                engine.interrupt(cardId: card.id)
            }
        }
        .keyboardShortcut(AppShortcut.stopAssistant.key, modifiers: AppShortcut.stopAssistant.modifiers)
        .hidden()

        // Cmd+R — reload the browser tab that is showing, or rename the card.
        // One key, two owners, so both are told and the one on screen answers:
        // the browser reloads only while its tab is selected, and the rename
        // opens only while none is. Which tab that is lives in the detail view,
        // not here.
        Button("") {
            let ctx = shortcutContext
            if AppShortcut.browserReload.isActive(in: ctx) {
                NotificationCenter.default.post(name: .browserReload, object: nil)
            }
            if AppShortcut.renameCard.isActive(in: ctx) {
                NotificationCenter.default.post(name: .renameSelectedCard, object: nil)
            }
        }
        .keyboardShortcut(AppShortcut.browserReload.key, modifiers: AppShortcut.browserReload.modifiers)
        .hidden()

        // Cmd+L — focus the active browser tab's address bar
        Button("") {
            guard AppShortcut.browserFocusAddress.isActive(in: shortcutContext) else { return }
            NotificationCenter.default.post(name: .browserFocusAddressBar, object: nil)
        }
        .keyboardShortcut(AppShortcut.browserFocusAddress.key, modifiers: AppShortcut.browserFocusAddress.modifiers)
        .hidden()

        // Cmd+Shift+T — reopen last closed tab (browser or terminal)
        Button("") {
            guard AppShortcut.reopenClosedTab.isActive(in: shortcutContext) else { return }
            NotificationCenter.default.post(name: .kanbanReopenClosedTab, object: nil)
        }
        .keyboardShortcut(AppShortcut.reopenClosedTab.key, modifiers: AppShortcut.reopenClosedTab.modifiers)
        .hidden()

        // Escape — context-dependent:
        // 1. In fullscreen mode: do nothing (don't close the card)
        // 2. In chat mode with Claude working: send interrupt (Ctrl+C)
        // 3. Otherwise: deselect card (close drawer)
        Button("") {
            guard AppShortcut.deselect.isActive(in: shortcutContext) else { return }
            if isExpandedDetail { return }
            if let card = store.state.selectedCard,
               let session = card.link.tmuxLink?.sessionName,
               card.activityState == .activelyWorking || card.activityState == .idleWaiting {
                if UserDefaults.standard.bool(forKey: "preferChatView") {
                    Task { try? await AppServices.tmux.sendInterrupt(sessionName: session) }
                    return
                }
            }
            store.dispatch(.selectCard(cardId: nil))
        }
            .keyboardShortcut(AppShortcut.deselect.key, modifiers: AppShortcut.deselect.modifiers)
            .hidden()
        Button("") { if AppShortcut.deleteCard.isActive(in: shortcutContext) { deleteSelectedCard() } }
            .keyboardShortcut(AppShortcut.deleteCard.key, modifiers: AppShortcut.deleteCard.modifiers)
            .hidden()
        Button("") { if AppShortcut.deleteCardForward.isActive(in: shortcutContext) { deleteSelectedCard() } }
            .keyboardShortcut(AppShortcut.deleteCardForward.key, modifiers: AppShortcut.deleteCardForward.modifiers)
            .hidden()

        // Cmd+1-9: terminal tab switching (when detail open) or project switching
        ForEach(Array(AppShortcut.allCases.filter { $0.projectIndex != nil }), id: \.projectIndex) { shortcut in
            Button("") {
                let ctx = shortcutContext
                if ctx.detailOpen && !ctx.paletteOpen {
                    selectTerminalTab(at: shortcut.projectIndex!)
                } else {
                    selectProject(at: shortcut.projectIndex!)
                }
            }
            .keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
            .hidden()
        }
    }

    private var paletteCommands: [CommandItem] {
        var cmds: [CommandItem] = [
            CommandItem("Open Settings", icon: "gear", shortcut: AppShortcut.openSettings.displayString) {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            },
            CommandItem("Toggle View Mode", icon: isExpandedDetail ? "square.split.2x1" : "list.bullet", shortcut: AppShortcut.toggleExpanded.displayString) { [self] in
                if isExpandedDetail {
                    isExpandedDetail = false
                    boardViewModeRaw = BoardViewMode.kanban.rawValue
                } else {
                    isExpandedDetail = true
                    showBoardInExpanded = true
                    boardViewModeRaw = BoardViewMode.list.rawValue
                }
            },
            CommandItem("New Task", icon: "plus", shortcut: AppShortcut.newTask.displayString) { [self] in
                presentNewTask()
            },
        ]

        // Card actions, so they only appear with a card open.
        cmds.append(contentsOf: selectedCardPaletteCommands)

        // Project switching
        let visibleProjects = store.state.configuredProjects.filter(\.visible)
        if !visibleProjects.isEmpty {
            cmds.append(CommandItem("Show All Projects", icon: "folder", shortcut: AppShortcut.project1.displayString) { [self] in
                setSelectedProject(nil)
            })
            for (i, project) in visibleProjects.enumerated() {
                let projectShortcuts: [AppShortcut] = [.project2, .project3, .project4, .project5, .project6, .project7, .project8, .project9]
                let shortcut = i < projectShortcuts.count ? projectShortcuts[i].displayString : nil
                let path = project.path
                cmds.append(CommandItem("Switch to \(project.name)", icon: "folder", shortcut: shortcut) { [self] in
                    setSelectedProject(path)
                })
            }
        }

        return cmds
    }

    /// Every action the card menus offer for the open card, read from the
    /// same catalog, plus the card shortcuts that have no menu item.
    private var selectedCardPaletteCommands: [CommandItem] {
        guard let card = store.state.selectedCard else { return [] }
        let catalog = CardActionCatalog(
            card: card,
            actions: cardMenuActions(for: card, onArchive: { presentArchiveDialog(cardId: card.id) }),
            showBranchInfo: true,
            availableProjects: projectList,
            enabledAssistants: assistantRegistry.available,
            environment: .live(for: card)
        )
        var cmds = catalog.paletteEntries.map { entry in
            CommandItem(id: entry.id, entry.title, icon: entry.icon, shortcut: entry.shortcut?.displayString, action: entry.run)
        }
        if !cmds.contains(where: { $0.id == "card-action:delete" }), card.link.source != .githubIssue {
            cmds.append(CommandItem(
                id: "card-action:delete", "Delete Card", icon: "trash",
                shortcut: AppShortcut.deleteCard.displayString
            ) { [self] in presentDialog(.confirmDelete(cardId: card.id)) })
        }
        if card.link.tmuxLink != nil {
            cmds.append(CommandItem(
                id: "card-action:newTerminal", "New Terminal Tab", icon: "plus.rectangle",
                shortcut: AppShortcut.newTerminal.displayString
            ) { [self] in createExtraTerminal(cardId: card.id) })
        }
        return cmds
    }

    var currentProjectName: String {
        guard let path = store.state.selectedProjectPath else { return "All Projects" }
        return store.state.configuredProjects.first(where: { $0.path == path })?.name
            ?? (path as NSString).lastPathComponent
    }

    var projectList: [(name: String, path: String)] {
        var seen = Set<String>()
        var result: [(name: String, path: String)] = []
        // Only configured projects — discovered paths are auto-assigned,
        // "Move to Project" is for intentionally moving between configured projects.
        for project in store.state.configuredProjects {
            guard seen.insert(project.path).inserted else { continue }
            result.append((name: project.name, path: project.path))
        }
        return result
    }

    private var projectCardCounts: [String: Int] {
        var counts: [String: Int] = [:]
        counts.reserveCapacity(store.state.configuredProjects.count)
        for link in store.state.links.values {
            guard let path = link.projectPath else { continue }
            counts[path, default: 0] += 1
        }
        return counts
    }

    private func subagentCount(for cardId: String) -> Int {
        SubagentHierarchy.descendantIds(of: cardId, in: store.state.links).count
    }

    private func showSubagents(for cardId: String) {
        subagentManagerTarget = SubagentManagerTarget(parentId: cardId)
    }

    var currentProjectHasRemote: Bool {
        store.state.globalRemoteSettings != nil
    }

    var currentSyncStatus: SyncStatus {
        if syncStatuses.isEmpty { return .notRunning }
        if syncStatuses.values.contains(.error) { return .error }
        if syncStatuses.values.contains(.conflicts) { return .conflicts }
        if syncStatuses.values.contains(.paused) { return .paused }
        if syncStatuses.values.contains(.staging) { return .staging }
        if syncStatuses.values.contains(.watching) { return .watching }
        return .notRunning
    }

    /// Find the card that should be selected after deleting the given card.
    /// Prefers the card directly below; if last in column, selects the one above.
    private func cardIdAfterDeletion(_ cardId: String) -> String? {
        if isExpandedDetail {
            let order = store.state.sidebarCardOrder
            guard let idx = order.firstIndex(where: { $0.id == cardId }) else { return nil }
            if idx + 1 < order.count { return order[idx + 1].id }
            return idx > 0 ? order[idx - 1].id : nil
        }
        for col in store.state.visibleColumns {
            let colCards = store.state.cards(in: col)
            if let idx = colCards.firstIndex(where: { $0.id == cardId }) {
                if idx + 1 < colCards.count {
                    return colCards[idx + 1].id
                } else if idx > 0 {
                    return colCards[idx - 1].id
                }
                return nil
            }
        }
        return nil
    }

    private func deleteSelectedCard() {
        if let cardId = store.state.selectedCardId {
            presentDialog(.confirmDelete(cardId: cardId))
        }
    }

    // MARK: - Card Actions

    /// The card actions the toolbar menu and the command palette run. The
    /// detail view's own menu builds its set with the sheets it owns, and
    /// this one asks it for those through `.cardDetailRequest`.
    private func cardMenuActions(for card: KanbanCodeCard, onArchive: (() -> Void)?) -> CardActionsMenuActions {
        let cardId = card.id
        let requestDetail: (CardDetailRequest) -> () -> Void = { request in
            { NotificationCenter.default.post(name: .cardDetailRequest, object: nil, userInfo: ["cardId": cardId, "request": request.rawValue]) }
        }
        return CardActionsMenuActions(
            onStart: { startCard(cardId: cardId) },
            onResume: { resumeCard(cardId: cardId) },
            onFork: { keepWorktree in forkCard(cardId: cardId, keepWorktree: keepWorktree) },
            onRenameRequest: { renamingCardId = cardId },
            onSetPinned: { isPinned in
                store.dispatch(.setCardPinned(cardId: cardId, isPinned: isPinned))
            },
            onSetSelfCompactContextThreshold: { threshold in
                store.dispatch(.setSelfCompactContextThreshold(cardId: cardId, thresholdTokens: threshold))
            },
            onCopyResumeCmd: { copyResumeCommand(cardId: cardId) },
            onCopyConversationMarkdown: { copyConversationMarkdown(cardId: cardId) },
            subagentCount: subagentCount(for: cardId),
            onShowSubagents: { showSubagents(for: cardId) },
            onTrimSession: { presentDialog(.confirmTrimSession(cardId: cardId)) },
            onCheckpoint: requestDetail(.checkpoint),
            onAddLink: { showAddLinkCardId = cardId },
            onUnlink: { linkType in store.dispatch(.unlinkFromCard(cardId: cardId, linkType: linkType)) },
            onDiscover: { discoverBranches(cardId: cardId) },
            onCleanupWorktree: { Task { await cleanupWorktree(cardId: cardId) } },
            canCleanupWorktree: canCleanupWorktree(for: card),
            onArchive: onArchive,
            onDelete: { presentDialog(.confirmDelete(cardId: cardId)) },
            onMoveToProject: { path in
                let name = projectList.first(where: { $0.path == path })?.name ?? (path as NSString).lastPathComponent
                presentDialog(.confirmMoveToProject(cardId: cardId, projectPath: path, projectName: name))
            },
            onMoveToFolder: { selectFolderForMove(cardId: cardId) },
            onMigrateAssistant: { target in
                presentDialog(.confirmMigration(cardId: cardId, targetAssistant: target, recentTurnLimit: nil))
            },
            onShowPromptHistory: requestDetail(.promptHistory),
            onShowVault: requestDetail(.vault)
        )
    }

    /// Copies the shell command that resumes the card's session in its project.
    private func copyResumeCommand(cardId: String) {
        guard let card = store.state.cards.first(where: { $0.id == cardId }) else { return }
        var cmd = ""
        if let projectPath = card.link.projectPath {
            cmd += "cd \(projectPath) && "
        }
        if let sessionId = card.link.sessionLink?.sessionId {
            cmd += card.link.effectiveAssistant.resumeCommand(
                sessionId: sessionId,
                skipPermissions: false,
                modelOverride: card.link.modelOverride
            )
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
    }

    private func discoverBranches(cardId: String) {
        Task { await engine.discoverBranches(cardId: cardId) }
    }

    // MARK: - Expanded Actions Menu

    private func expandedActionsMenu(for card: KanbanCodeCard) -> some View {
        Menu {
            Section("Show") {
                ForEach(DetailTab.available(for: card), id: \.self) { tab in
                    Button {
                        detailTab = tab
                    } label: {
                        if detailTab == tab {
                            Label(tab.title, systemImage: "checkmark")
                        } else {
                            Text(tab.title)
                        }
                    }
                }
            }
            Divider()
            CardActionsMenu(
                card: card,
                actions: cardMenuActions(for: card, onArchive: nil),
                showBranchInfo: true,
                availableProjects: projectList,
                enabledAssistants: assistantRegistry.available
            )
        } label: {
            Image(systemName: "ellipsis")
        }
        .help("More actions")
    }

    // MARK: - Keyboard Navigation

    /// Installs an NSEvent local monitor for arrow keys + Enter.
    /// Skips handling when a terminal view (LocalProcessTerminalView) is the first responder,
    /// so typing in the Claude Code terminal works normally.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Don't intercept if a terminal, text field, text view, or table has focus
            if let responder = event.window?.firstResponder {
                let responderType = String(describing: type(of: responder))
                if responderType.contains("Terminal")
                    || responder is NSTextView
                    || responder is NSTextField
                    || responder is NSTableView {
                    return event
                }
            }

            switch event.specialKey {
            case .upArrow:
                navigateCard(.up); return nil
            case .downArrow:
                navigateCard(.down); return nil
            case .leftArrow:
                navigateCard(.left); return nil
            case .rightArrow:
                navigateCard(.right); return nil
            case .carriageReturn, .newline, .enter:
                // Confirm pending delete alert via Enter
                if case .confirmDelete(let cardId) = activeDialog {
                    let card = store.state.cards.first(where: { $0.id == cardId })
                    let nextId = cardIdAfterDeletion(cardId)
                    store.dispatch(.deleteCard(cardId: cardId))
                    dismissDialog()
                    if let nextId {
                        store.dispatch(.selectCard(cardId: nextId))
                    }
                    offerWorktreeCleanupIfNeeded(card: card)
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private enum NavDirection { case up, down, left, right, open }

    private func navigateCard(_ direction: NavDirection) {
        if isExpandedDetail {
            navigateSidebar(direction)
            return
        }
        let columns = store.state.visibleColumns
        guard !columns.isEmpty else { return }

        // If opening and a card is selected, just ensure inspector is visible (it already is via binding)
        if direction == .open {
            if store.state.selectedCardId == nil {
                // Select first card in first non-empty column
                for col in columns {
                    let colCards = store.state.cards(in: col)
                    if let first = colCards.first {
                        store.dispatch(.selectCard(cardId: first.id))
                        return
                    }
                }
            }
            return
        }

        // Find current card's column and index
        guard let selectedId = store.state.selectedCardId else {
            // Nothing selected — select first card in first non-empty column
            for col in columns {
                let colCards = store.state.cards(in: col)
                if let first = colCards.first {
                    store.dispatch(.selectCard(cardId: first.id))
                    return
                }
            }
            return
        }

        // Find which column and index the selected card is in
        var currentCol: KanbanCodeColumn?
        var currentIndex = 0
        for col in columns {
            let colCards = store.state.cards(in: col)
            if let idx = colCards.firstIndex(where: { $0.id == selectedId }) {
                currentCol = col
                currentIndex = idx
                break
            }
        }

        guard let col = currentCol else { return }
        let colCards = store.state.cards(in: col)

        switch direction {
        case .down:
            let nextIndex = min(currentIndex + 1, colCards.count - 1)
            store.dispatch(.selectCard(cardId: colCards[nextIndex].id))
        case .up:
            let prevIndex = max(currentIndex - 1, 0)
            store.dispatch(.selectCard(cardId: colCards[prevIndex].id))
        case .left, .right:
            guard let colIdx = columns.firstIndex(of: col) else { return }
            let step = direction == .left ? -1 : 1
            var targetColIdx = colIdx + step
            // Skip empty columns
            while targetColIdx >= 0, targetColIdx < columns.count {
                let targetCards = store.state.cards(in: columns[targetColIdx])
                if !targetCards.isEmpty {
                    let targetIndex = min(currentIndex, targetCards.count - 1)
                    store.dispatch(.selectCard(cardId: targetCards[targetIndex].id))
                    return
                }
                targetColIdx += step
            }
        case .open:
            break // handled above
        }
    }

    /// Arrow keys follow the sidebar: up and down go card by card, left and
    /// right jump to the previous or next section.
    private func navigateSidebar(_ direction: NavDirection) {
        let sections = store.state.sidebarSections.filter { !$0.cards.isEmpty }
        let order = sections.flatMap(\.cards)
        guard let first = order.first else { return }
        guard let selectedId = store.state.selectedCardId,
              let index = order.firstIndex(where: { $0.id == selectedId }) else {
            if direction != .open || store.state.selectedCardId == nil {
                store.dispatch(.selectCard(cardId: first.id))
            }
            return
        }
        switch direction {
        case .open:
            return
        case .down:
            store.dispatch(.selectCard(cardId: order[min(index + 1, order.count - 1)].id))
        case .up:
            store.dispatch(.selectCard(cardId: order[max(index - 1, 0)].id))
        case .left, .right:
            guard let sectionIndex = sections.firstIndex(where: { $0.cards.contains { $0.id == selectedId } }) else { return }
            let target = sectionIndex + (direction == .left ? -1 : 1)
            guard sections.indices.contains(target), let card = sections[target].cards.first else { return }
            store.dispatch(.selectCard(cardId: card.id))
        }
    }

    private var isTerminalFocused: Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return String(describing: type(of: responder)).contains("Terminal")
    }

    private func openPalette(initialQuery: String = "") {
        // Check terminal focus via first responder first, fall back to tab+tmux heuristic
        // (by the time this runs, the shortcut may have stolen first responder from terminal)
        let terminalWasFocused = isTerminalFocused || (
            detailTab == .terminal
            && store.state.selectedCardId.flatMap({ store.state.links[$0]?.tmuxLink }) != nil
        )
        terminalHadFocusBeforeSearch = terminalWasFocused
        searchInitialQuery = initialQuery
        showSearch = true
    }

    /// Pin or unpin whatever card is selected, and say which way it went. The
    /// pinned row sits at the top of the board, far from the card you pressed
    /// this on, so without the banner the only feedback is a card you were not
    /// looking at moving.
    private func togglePinOnSelectedCard() {
        guard AppShortcut.togglePin.isActive(in: shortcutContext),
              let card = store.state.selectedCard else { return }
        let pinning = !card.link.isPinned
        store.dispatch(.setCardPinned(cardId: card.id, isPinned: pinning))
        store.dispatch(.setNotice(
            pinning
                ? "Card pinned, press \(AppShortcut.togglePin.displayString) again to unpin"
                : "Card unpinned",
            kind: .success
        ))
    }

    /// Archive whatever card is open, after asking.
    ///
    /// Always asks, unlike the menu item, which goes straight through for a
    /// card with no terminal to kill. A keystroke is easy to hit by accident,
    /// and archiving takes the card off the board.
    private func archiveSelectedCard() {
        guard AppShortcut.archiveCard.isActive(in: shortcutContext),
              let cardId = store.state.selectedCardId,
              store.state.links[cardId] != nil else { return }
        presentArchiveDialog(cardId: cardId)
    }

    private func closePalette() {
        showSearch = false
        if terminalHadFocusBeforeSearch {
            // One turn past the render that removes the palette, so the terminal
            // is back in the responder chain by the time it is asked to take
            // focus. Direct AppKit focus, as the SwiftUI binding path can miss
            // updates.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                refocusTerminal()
            }
        } else if detailTab == .history {
            // Same idea for the chat composer, which is where the keyboard was
            // before the palette took it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NotificationCenter.default.post(name: .chatComposerRefocus, object: nil)
            }
        }
    }

    private func refocusTerminal() {
        guard let window = NSApp.keyWindow,
              let contentView = window.contentView else { return }
        func findTerminal(in view: NSView) -> NSView? {
            let typeName = String(describing: type(of: view))
            if typeName.contains("TerminalView"), view.acceptsFirstResponder, !view.isHidden {
                return view
            }
            for sub in view.subviews where !sub.isHidden {
                if let found = findTerminal(in: sub) { return found }
            }
            return nil
        }
        if let terminal = findTerminal(in: contentView) {
            window.makeFirstResponder(terminal)
        }
    }

    /// When a card is selected from the palette and we're filtering by project,
    /// switch to the card's project so it's visible in the sidebar.
    private func switchToProjectIfNeeded(for card: KanbanCodeCard) {
        guard store.state.selectedProjectPath != nil,
              let cardProject = card.link.projectPath,
              cardProject != store.state.selectedProjectPath else { return }
        setSelectedProject(cardProject)
    }

    private func setSelectedProject(_ path: String?) {
        store.dispatch(.setSelectedProject(path))
        selectedProjectPersisted = path ?? ""
    }

    private func selectProject(at index: Int) {
        if index == 0 {
            setSelectedProject(nil)
            return
        }
        let visibleProjects = store.state.configuredProjects.filter(\.visible)
        let projectIndex = index - 1
        guard projectIndex < visibleProjects.count else { return }
        setSelectedProject(visibleProjects[projectIndex].path)
    }

    private func selectTerminalTab(at index: Int) {
        NotificationCenter.default.post(
            name: .kanbanSelectTerminalTab,
            object: nil,
            userInfo: ["index": index]
        )
    }

    private func addDroppedFolder(_ url: URL) {
        let path = url.path
        let project = Project(path: path)
        Task {
            try? await settingsStore.addProject(project)
            await store.loadSettingsAndCache()
            await store.reconcile()
            setSelectedProject(path)
        }
    }

    private func addProjectViaFolderPicker() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Select a project directory"
        panel.prompt = "Add Project"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        let project = Project(path: path)
        Task {
            try? await settingsStore.addProject(project)
            await store.loadSettingsAndCache()
            await store.reconcile()
            setSelectedProject(path)
        }
    }

    private func addDiscoveredProject(path: String) {
        let project = Project(path: path)
        Task {
            try? await settingsStore.addProject(project)
            await store.loadSettingsAndCache()
            await store.reconcile()
            setSelectedProject(path)
        }
    }

    /// Open a project by path — select it if it exists, otherwise create and select it.
    /// Called from the `kanban` CLI via file-based IPC.
    private func openOrCreateProject(path: String) {
        // Check if project already exists (match by path or repoRoot)
        if store.state.configuredProjects.contains(where: { $0.path == path || $0.repoRoot == path }) {
            setSelectedProject(path)
            return
        }
        // Project doesn't exist — create it, select first to avoid empty flash
        let project = Project(path: path)
        setSelectedProject(path)
        Task {
            try? await settingsStore.addProject(project)
            await store.loadSettingsAndCache()
            await store.reconcile()
        }
    }

    // MARK: - Add from Path Sheet

    private var addFromPathSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Project")
                .font(.app(.title3))
                .fontWeight(.semibold)

            TextField("Project path (e.g. ~/Projects/my-repo)", text: $addFromPathText)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") {
                    showAddFromPath = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Add") {
                    let path = (addFromPathText as NSString).expandingTildeInPath
                    let project = Project(path: path)
                    Task {
                        try? await settingsStore.addProject(project)
                        await store.loadSettingsAndCache()
                        await store.reconcile()
                        setSelectedProject(path)
                    }
                    showAddFromPath = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(addFromPathText.isEmpty)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func applyAppearance() {
        switch appearanceMode {
        case .auto: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func presentNewTask() {
        showNewTask = true
    }

    private func handleColumnBackgroundClick(_ column: KanbanCodeColumn) {
        guard column.allowsBoardTaskCreation else { return }
        presentNewTask()
    }

    private func createManualTask(prompt: String, projectPath: String?, title: String? = nil, startImmediately: Bool = false, images: [ImageAttachment] = []) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let title, !title.isEmpty {
            name = String(title.prefix(100))
        } else {
            let firstLine = trimmed.components(separatedBy: .newlines).first ?? trimmed
            name = String(firstLine.prefix(100))
        }
        let imagePaths: [String]? = images.isEmpty ? nil : images.compactMap { img in
            var mutable = img
            return try? mutable.saveToPersistent()
        }
        let link = Link(
            name: name,
            projectPath: projectPath,
            column: startImmediately ? .inProgress : .backlog,
            source: .manual,
            origin: .human,
            promptBody: trimmed,
            promptImagePaths: imagePaths
        )

        store.dispatch(.createManualTask(link))
        KanbanCodeLog.info("manual-task", "Created manual task card=\(link.id.prefix(12)) name='\(name)' project=\(projectPath ?? "nil") startImmediately=\(startImmediately)")

        if startImmediately {
            startCard(cardId: link.id)
        }
    }

    private func createManualTaskAndLaunch(prompt: String, projectPath: String?, title: String? = nil, createWorktree: Bool, runRemotely: Bool, skipPermissions: Bool = true, commandOverride: String? = nil, images: [ImageAttachment] = [], assistant: CodingAssistant = .claude, apiServiceId: String? = nil, runtime: SessionRuntime? = nil) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let title, !title.isEmpty {
            name = String(title.prefix(100))
        } else {
            let firstLine = trimmed.components(separatedBy: .newlines).first ?? trimmed
            name = String(firstLine.prefix(100))
        }
        let imagePaths: [String]? = images.isEmpty ? nil : images.compactMap { img in
            var mutable = img
            return try? mutable.saveToPersistent()
        }
        var link = Link(
            name: name,
            projectPath: projectPath,
            column: .inProgress,
            source: .manual,
            origin: .human,
            promptBody: trimmed,
            promptImagePaths: imagePaths,
            assistant: assistant
        )
        link.apiServiceId = apiServiceId
        link.runtime = runtime
        let effectivePath = projectPath ?? NSHomeDirectory()

        store.dispatch(.createManualTask(link))
        KanbanCodeLog.info("manual-task", "Created & launching task card=\(link.id.prefix(12)) name='\(name)' project=\(effectivePath)")

        Task {
            let settings = try? await settingsStore.read()
            let project = settings?.projects.first(where: { $0.path == effectivePath })
            let builtPrompt = PromptBuilder.buildPrompt(card: link, project: project, settings: settings)

            let wtName: String? = (createWorktree && assistant.supportsWorktree) ? "" : nil
            let machineChoice = pendingMachineChoice
            pendingMachineChoice = nil
            executeLaunch(cardId: link.id, prompt: builtPrompt, projectPath: effectivePath, worktreeName: wtName, runRemotely: runRemotely, skipPermissions: skipPermissions, commandOverride: commandOverride, images: images, assistant: assistant, machineChoice: machineChoice)
        }
    }


    // MARK: - Archive

    private func archiveCard(cardId: String) {
        guard let card = store.state.cards.first(where: { $0.id == cardId }) else { return }
        // Destroying a machine is always confirmed, even with no terminal open.
        if card.link.tmuxLink != nil || store.state.runsOnDisposableMachine(cardId) {
            presentArchiveDialog(cardId: cardId)
        } else {
            store.dispatch(.archiveCard(cardId: cardId))
            offerWorktreeCleanupIfNeeded(card: card)
        }
    }

    // MARK: - Drag & Drop

    private func handleDrop(cardId: String, to column: KanbanCodeColumn) {
        guard let card = store.state.cards.first(where: { $0.id == cardId }) else { return }
        switch CardDropIntent.resolve(card, to: column) {
        case .start:
            startCard(cardId: cardId)
        case .resume:
            resumeCard(cardId: cardId)
        case .archive:
            archiveCard(cardId: cardId)
        case .move:
            store.dispatch(.moveCard(cardId: cardId, to: column))
        case .invalid(let message):
            store.dispatch(.setNotice(message, kind: .warning))
        }
    }


    // MARK: - Channels UI

    private func onlineCount(for ch: Channel) -> Int {
        let live = store.state.tmuxSessions
        return ch.members.reduce(0) { acc, m in
            guard let cardId = m.cardId, let link = store.state.links[cardId] else {
                return acc + (m.cardId == nil ? 1 : 0)
            }
            if let sess = link.tmuxLink?.sessionName, live.contains(sess) {
                return acc + 1
            }
            return acc
        }
    }

    private func unreadCount(for ch: Channel) -> Int {
        // If the user is actively looking at this channel, there are no unread
        // messages — by definition.
        if store.state.selectedChannelName == ch.name && store.state.appIsFrontmost {
            return 0
        }
        let msgs = store.state.channelMessages[ch.name] ?? []
        guard !msgs.isEmpty else { return 0 }
        let myHandle = store.state.humanHandle

        // Only real chat messages (not joins/leaves) count toward unread.
        let realMsgs = msgs.filter { $0.type == .message }
        guard !realMsgs.isEmpty else { return 0 }

        // No marker = treat as fully read. The reducer seeds the marker on
        // first-load to avoid blasting N unreads for pre-existing history.
        guard let lastReadId = store.state.channelLastReadMessageId[ch.name] else {
            return 0
        }

        // Count messages strictly after `lastReadId`, skipping my own.
        if let idx = realMsgs.firstIndex(where: { $0.id == lastReadId }) {
            return realMsgs[(idx + 1)...].filter {
                !($0.from.cardId == nil && $0.from.handle == myHandle)
            }.count
        }
        // lastReadId isn't in the current slice (rare — rotation, message
        // deletion). Fall back to counting everything not from me.
        return realMsgs.filter {
            !($0.from.cardId == nil && $0.from.handle == myHandle)
        }.count
    }

    @ViewBuilder
    private func channelChatContent(channel: Channel) -> some View {
        let msgs = store.state.channelMessages[channel.name] ?? []
        let onlineMap = channelOnlineByHandle(channel)
        let activityMap = channelActivityByHandle(channel)
        let pullRequests = channelPullRequestReferences(channel: channel, messages: msgs)
        let channelCardIds = channelParticipantCardIds(channel: channel, messages: msgs)
        let baseURLs = Dictionary(uniqueKeysWithValues: channelCardIds.compactMap { cardId in
            channelGithubBaseURLByCardId[cardId].map { (cardId, $0) }
        })
        ChannelChatView(
            channel: channel,
            messages: msgs,
            onlineByHandle: onlineMap,
            onSend: { body, imagePaths in
                store.dispatch(.sendChannelMessage(channelName: channel.name, body: body, imagePaths: imagePaths))
                channelDraftImages.removeValue(forKey: channel.name)
            },
            onClose: { store.dispatch(.selectChannel(name: nil)) },
            onCopyDMCommand: { m in
                let cmd = "kanban dm @\(m.handle) \"your message here\""
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cmd, forType: .string)
            },
            onOpenDM: { m in
                let other = ChannelParticipant(cardId: m.cardId, handle: m.handle)
                store.dispatch(.selectDM(other: other))
            },
            onOpenCard: { cardId in
                openCardFromChat(cardId)
            },
            onKickMember: { m in
                let who = ChannelParticipant(cardId: m.cardId, handle: m.handle)
                store.dispatch(.kickChannelMember(channelName: channel.name, member: who))
            },
            activityByHandle: activityMap,
            myHandle: store.state.humanHandle,
            pullRequests: pullRequests,
            pullRequestBaseURLsByCardId: baseURLs,
            focusRequestToken: channelFocusRequestToken,
            onLoadSearchMessages: { limit in
                let channelsStore = ChannelsStore()
                return await channelsStore.loadMessages(channel: channel.name, limit: limit)
            },
            draft: Binding(
                get: { store.state.channelDrafts[channel.name] ?? "" },
                set: { store.dispatch(.setChannelDraft(channelName: channel.name, body: $0)) }
            ),
            draftImages: Binding(
                get: { channelDraftImages[channel.name] ?? [] },
                set: { newValue in
                    if newValue.isEmpty {
                        channelDraftImages.removeValue(forKey: channel.name)
                    } else {
                        channelDraftImages[channel.name] = newValue
                    }
                }
            ),
            shareController: shareController,
            onCopyConversationMarkdown: {
                copyChannelConversationMarkdown(channelName: channel.name)
            }
        )
        .id("channel:\(channel.name)")
        .task(id: channelGithubBaseURLResolutionKey(channel: channel, messages: msgs)) {
            await resolveChannelGithubBaseURLs(channel: channel, messages: msgs)
        }
    }

    private func channelParticipantCardIds(
        channel: Channel,
        messages: [ChannelMessage]
    ) -> [String] {
        var cardIds = Set<String>()
        for member in channel.members {
            if let cardId = member.cardId { cardIds.insert(cardId) }
        }
        for message in messages {
            if let cardId = message.from.cardId { cardIds.insert(cardId) }
        }
        return cardIds.sorted()
    }

    private func channelGithubBaseURLResolutionKey(
        channel: Channel,
        messages: [ChannelMessage]
    ) -> String {
        let cardIds = channelParticipantCardIds(channel: channel, messages: messages)
        let paths = cardIds.compactMap { store.state.links[$0]?.projectPath }
        return ([channel.name] + cardIds + paths).joined(separator: "|")
    }

    @MainActor
    private func resolveChannelGithubBaseURLs(
        channel: Channel,
        messages: [ChannelMessage]
    ) async {
        let missing = channelParticipantCardIds(channel: channel, messages: messages).compactMap { cardId -> (String, String)? in
            guard channelGithubBaseURLByCardId[cardId] == nil,
                  let projectPath = store.state.links[cardId]?.projectPath
            else { return nil }
            return (cardId, projectPath)
        }
        guard !missing.isEmpty else { return }

        let resolved = await withTaskGroup(of: (String, String?).self) { group in
            for (cardId, projectPath) in missing {
                group.addTask {
                    let base = await GitRemoteResolver.shared.githubBaseURL(for: projectPath)
                    return (cardId, base)
                }
            }
            var values: [(String, String?)] = []
            for await value in group {
                values.append(value)
            }
            return values
        }

        for (cardId, base) in resolved {
            if let base {
                channelGithubBaseURLByCardId[cardId] = base
            }
        }
    }

    private func channelPullRequestReferences(
        channel: Channel,
        messages: [ChannelMessage]
    ) -> [ChannelPullRequestReference] {
        var handlesByCardId: [String: String] = [:]
        for member in channel.members {
            if let cardId = member.cardId {
                handlesByCardId[cardId] = member.handle
            }
        }
        for message in messages {
            if let cardId = message.from.cardId {
                handlesByCardId[cardId] = message.from.handle
            }
        }

        var refs: [ChannelPullRequestReference] = []
        var seen: Set<String> = []
        for cardId in handlesByCardId.keys.sorted() {
            guard let link = store.state.links[cardId] else { continue }
            let handle = handlesByCardId[cardId] ?? link.name ?? cardId
            for pr in link.prLinks {
                let key = pr.url ?? "\(link.projectPath ?? "")#\(pr.number)"
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                refs.append(ChannelPullRequestReference(
                    id: key,
                    number: pr.number,
                    url: pr.url.flatMap(URL.init(string:)),
                    status: pr.status,
                    unresolvedThreads: pr.unresolvedThreads ?? 0,
                    title: pr.title,
                    handle: handle,
                    cardId: cardId
                ))
            }
        }
        return refs.sorted {
            let leftRank = prStatusDisplayRank($0.status)
            let rightRank = prStatusDisplayRank($1.status)
            if leftRank != rightRank { return leftRank < rightRank }
            if $0.number != $1.number { return $0.number < $1.number }
            return $0.handle < $1.handle
        }
    }

    private func channelActivityByHandle(_ ch: Channel) -> [String: ActivityState] {
        var out: [String: ActivityState] = [:]
        for m in ch.members {
            guard let cardId = m.cardId, let link = store.state.links[cardId],
                  let sid = link.sessionLink?.sessionId,
                  let state = store.state.activityMap[sid]
            else { continue }
            out[m.handle] = state
        }
        return out
    }

    @ViewBuilder
    private func dmChatContent(other: ChannelParticipant) -> some View {
        let key = Reducer.dmKey(other)
        let msgs = store.state.dmMessages[key] ?? []
        let online: Bool = {
            guard let cid = other.cardId, let link = store.state.links[cid],
                  let sess = link.tmuxLink?.sessionName else { return false }
            return store.state.tmuxSessions.contains(sess)
        }()
        DMChatView(
            other: other,
            messages: msgs,
            onlineForOther: online,
            onSend: { body, imagePaths in
                store.dispatch(.sendDirectMessage(to: other, body: body, imagePaths: imagePaths))
                dmDraftImages.removeValue(forKey: key)
            },
            onClose: { store.dispatch(.selectDM(other: nil)) },
            onOpenCard: { cardId in
                openCardFromChat(cardId)
            },
            myHandle: store.state.humanHandle,
            draft: Binding(
                get: { store.state.dmDrafts[key] ?? "" },
                set: { store.dispatch(.setDMDraft(other: other, body: $0)) }
            ),
            draftImages: Binding(
                get: { dmDraftImages[key] ?? [] },
                set: { newValue in
                    if newValue.isEmpty {
                        dmDraftImages.removeValue(forKey: key)
                    } else {
                        dmDraftImages[key] = newValue
                    }
                }
            )
        )
        .id("dm:\(key)")
    }

    private func openCardFromChat(_ cardId: String) {
        guard let card = store.state.cards.first(where: { $0.id == cardId }) else { return }
        switchToProjectIfNeeded(for: card)
        store.dispatch(.selectChannel(name: nil))
        store.dispatch(.selectDM(other: nil))
        store.dispatch(.selectCard(cardId: cardId))
    }

    private func channelOnlineByHandle(_ ch: Channel) -> [String: Bool] {
        let live = store.state.tmuxSessions
        var out: [String: Bool] = [:]
        for m in ch.members {
            if let cardId = m.cardId, let link = store.state.links[cardId],
               let sess = link.tmuxLink?.sessionName {
                out[m.handle] = live.contains(sess)
            } else {
                // User / cardless: always "online" (the human is the app)
                out[m.handle] = m.cardId == nil
            }
        }
        return out
    }

    /// Adds back the Kanban entries missing from the settings of the
    /// assistants whose hooks the user installed.
    nonisolated static func restoreMissingHooks() {
        for assistant in CodingAssistant.allCases where assistant.supportsHooks {
            let restored = HookRestorer.restoreMissing(for: assistant)
            if !restored.isEmpty {
                KanbanCodeLog.info("hooks", "restored \(assistant.displayName) hooks missing from its settings: \(restored.joined(separator: ", "))")
            }
        }
    }

    nonisolated static func keepHooksInPlace() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(120))
            restoreMissingHooks()
        }
    }

    @MainActor
    private func registerMemoryDiagnosticsProviders() {
        MemoryDiagnostics.shared.registerMainActorMetricProvider(name: "app-state") {
            let state = store.state
            let channelMessageCounts = state.channelMessages.mapValues(\.count)
            let totalChannelMessages = channelMessageCounts.values.reduce(0, +)
            let largestChannel = channelMessageCounts.max { $0.value < $1.value }
            let dmMessageCounts = state.dmMessages.mapValues(\.count)
            let totalDMMessages = dmMessageCounts.values.reduce(0, +)
            let largestDM = dmMessageCounts.max { $0.value < $1.value }
            let queuedPrompts = state.links.values.reduce(0) { $0 + ($1.queuedPrompts?.count ?? 0) }
            let browserTabLinks = state.links.values.reduce(0) { $0 + ($1.browserTabs?.count ?? 0) }
            let prLinks = state.links.values.reduce(0) { $0 + $1.prLinks.count }
            let channelDraftChars = state.channelDrafts.values.reduce(0) { $0 + $1.count }
            let dmDraftChars = state.dmDrafts.values.reduce(0) { $0 + $1.count }
            return [
                "links=\(state.links.count)",
                "cards=\(state.cards.count)",
                "filtered=\(state.filteredCards.count)",
                "sessions=\(state.sessions.count)",
                "activity=\(state.activityMap.count)",
                "channels=\(state.channels.count)",
                "loadedChannels=\(state.channelMessages.count)",
                "channelMessages=\(totalChannelMessages)",
                "largestChannel=\(largestChannel.map { "#\($0.key):\($0.value)" } ?? "none")",
                "loadedDMs=\(state.dmMessages.count)",
                "dmMessages=\(totalDMMessages)",
                "largestDM=\(largestDM.map { "\($0.key):\($0.value)" } ?? "none")",
                "channelDrafts=\(state.channelDrafts.count)/\(channelDraftChars)chars",
                "dmDrafts=\(state.dmDrafts.count)/\(dmDraftChars)chars",
                "queuedPrompts=\(queuedPrompts)",
                "browserTabLinks=\(browserTabLinks)",
                "prLinks=\(prLinks)",
                "busyCards=\(state.busyCards.count)",
                "pinned=\(state.pinnedCards.count)"
            ].joined(separator: " ")
        }
        MemoryDiagnostics.shared.registerMainActorMetricProvider(name: "ui-caches") {
            [
                TerminalCache.shared.diagnosticSummary(),
                BrowserTabCache.shared.diagnosticSummary(),
                self.draftImageDiagnosticSummary()
            ].joined(separator: " ")
        }
    }

    @MainActor
    private func draftImageDiagnosticSummary() -> String {
        let channelImageCount = channelDraftImages.values.reduce(0) { $0 + $1.count }
        let channelImageBytes = channelDraftImages.values.flatMap { $0 }.reduce(0) { $0 + $1.count }
        let dmImageCount = dmDraftImages.values.reduce(0) { $0 + $1.count }
        let dmImageBytes = dmDraftImages.values.flatMap { $0 }.reduce(0) { $0 + $1.count }
        return "draftImages channels=\(channelDraftImages.count)/\(channelImageCount)/\(Self.formatBytes(channelImageBytes)) dms=\(dmDraftImages.count)/\(dmImageCount)/\(Self.formatBytes(dmImageBytes))"
    }

    nonisolated private static func formatBytes(_ bytes: Int) -> String {
        let mib = Double(bytes) / 1024 / 1024
        if mib >= 1024 {
            return String(format: "%.2fGiB", mib / 1024)
        }
        return String(format: "%.1fMiB", mib)
    }

    // Launch, resume, fork, migration, worktree cleanup, and sync status
    // methods have been extracted to:
    // - ContentView+Launch.swift
    // - ContentView+Sync.swift
    // - ContentView+Worktree.swift
}
