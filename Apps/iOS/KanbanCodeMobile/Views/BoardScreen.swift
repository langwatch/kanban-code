import SwiftUI
import KanbanCodeRemoteKit

struct BoardScreen: View {
    let fleet: FleetModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [BoardRoute] = []
    /// The board's rows while a card is open on top of it. A list that
    /// changes while covered reloads when focus comes back to one of its
    /// cells, which UIKit refuses with a crash; so it waits for the card to close.
    @State private var covered: (sections: [BoardSection], down: [BoardModel], older: [FleetCard],
                                 conversations: [ConversationSearch.Hit])?
    @State private var search = ""
    /// Matches among the cards the phone does not hold, from the masters.
    @State private var older: CardSearchModel
    @State private var showNewTask = false
    @State private var showAddMac = false
    @State private var showMachines = false
    @State private var showArchived = false
    @State private var showAttention = false
    @State private var attentionFocus: String?
    @State private var actions: CardActionController
    @State private var expandedSections: Set<String> = []
    /// The conversation being renamed from its row, and the title typed.
    @State private var renameTarget: ConversationModel?
    @State private var renamingConversation = false
    @State private var newConversationTitle = ""
    @State private var conversationError: String?
    /// Project name the board is narrowed to, "" for every project.
    @AppStorage("projectFilter.fleet") private var projectFilter = ""
    /// The board leaves out the cards agents created. Per phone.
    @AppStorage("hidesAgentCards") private var hidesAgentCards = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// The sidebar was hidden with its button, kept across launches.
    @SceneStorage("sidebarHidden") private var sidebarHidden = false
    /// Size of the split view, to tell a display too narrow for the
    /// sidebar beside a card (an unfolded Duo held upright, an iPad in
    /// portrait).
    @State private var splitSize: CGSize = .zero
    /// On a narrow display the sidebar lies over the card; it shows until a
    /// card is picked, or when opened with its button.
    @State private var overlaySidebarShown = false
    /// The cards and conversations opened one after another, for Back and
    /// Forward (Cmd+[ and Cmd+]), as on the Mac.
    @State private var history = NavigationHistory<BoardRoute>()
    /// The next change of the open card comes from Back or Forward.
    @State private var isWalkingHistory = false
    /// The card or conversation open last, so the sidebar lands on it after
    /// it closes (back to the board on an iPhone).
    @State private var lastRoute: BoardRoute?
    /// The next change of the open card was a tap in the sidebar, where the
    /// row is already in sight: the list stays where it is.
    @State private var pickedInSidebar = false

    /// Cards shown per column before a "Show all" row.
    private static let columnPreviewCount = ProcessInfo.processInfo.environment["KANBANCODE_COLUMN_PREVIEW"].flatMap(Int.init) ?? 15

    init(fleet: FleetModel) {
        self.fleet = fleet
        _actions = State(initialValue: CardActionController(fleet: fleet))
        _older = State(initialValue: CardSearchModel(fleet: fleet))
    }

    /// The only master, when there is one.
    private var single: BoardModel? { fleet.isMulti ? nil : fleet.masters.first }

    var body: some View {
        // One navigation state for both widths: compact width (an iPhone, a
        // folded iPhone Duo) collapses the split view into a single stack,
        // regular width (an iPad, an unfolded iPhone Duo) shows the board in
        // the sidebar and the open card beside it. `path.first` is what the
        // sidebar selects, the rest is pushed over it in the detail column,
        // so folding or unfolding keeps the open card open.
        NavigationSplitView(columnVisibility: columns) {
            content
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .searchable(text: $search, prompt: "Search cards and conversations")
                .refreshable { await refreshAll() }
                .scrollDismissesKeyboard(.immediately)
                .toolbar { toolbar }
                .cardActions(actions)
                .alert("Rename conversation", isPresented: $renamingConversation) {
                    TextField("Title", text: $newConversationTitle)
                        .accessibilityIdentifier("conversationTitleField")
                    Button("Cancel", role: .cancel) {}
                    Button("Rename") { renameConversation() }
                        .accessibilityIdentifier("conversationRenameConfirm")
                }
                .alert("Something went wrong", isPresented: Binding(
                    get: { conversationError != nil }, set: { if !$0 { conversationError = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(conversationError ?? "")
                }
                // The system's sidebar width, held in every posture: a
                // half-open iPhone Duo would otherwise widen the sidebar to
                // the fold, and the display is one screen, not two halves.
                .navigationSplitViewColumnWidth(320)
        } detail: {
            NavigationStack(path: detailPath) {
                detailRoot
                    .navigationDestination(for: BoardRoute.self) { destination($0) }
                    .toolbar { historyButtons }
                    .background { hiddenBackShortcut }
            }
        }
        .sidebarOverCard(isNarrow)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { splitSize = $0 }
        .onChange(of: path.first) { old, new in
            overlaySidebarShown = false
            if let new { lastRoute = new }
            if isWalkingHistory {
                isWalkingHistory = false
            } else {
                history.record(from: old, to: new)
            }
        }
        .task { fleet.start() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { fleet.reconnectDown() }
        }
        .onChange(of: search) { _, text in older.update(text) }
        .onChange(of: isCovered) { _, isCovered in
            covered = isCovered ? (sections(of: fleet.cards), downMasters, olderRows, conversationHits) : nil
        }
        .sheet(isPresented: $showNewTask) {
            NewTaskSheet(fleet: fleet) { card, master in
                master.upsert(card)
                path = [.card(card.id)]
            }
        }
        .sheet(isPresented: $showAddMac) {
            NavigationStack { PairingView() }
        }
        .sheet(isPresented: $showMachines) {
            MachinesView(fleet: fleet)
        }
        .sheet(isPresented: $showArchived) {
            ArchivedCardsSheet(fleet: fleet)
        }
        .sheet(isPresented: $showAttention) {
            AttentionListView(fleet: fleet, openCard: { id in path = [.card(id)] }, focusId: attentionFocus)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openAttention)) { note in
            _ = PushTap.shared.take()
            attentionFocus = note.object as? String
            showAttention = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .openCard)) { note in
            _ = PushTap.shared.take()
            if let id = note.object as? String { path = [.card(id)] }
        }
        .onAppear {
            switch PushTap.shared.take() {
            case .attention(let id)?:
                attentionFocus = id
                showAttention = true
            case .card(let id)?:
                path = [.card(id)]
            case nil:
                break
            }
        }
    }

    /// What the split view shows: the sidebar unless the user hid it. Only
    /// the user's own changes at regular width are kept. Going to the
    /// background or to the app switcher resizes the scene, and the split
    /// view collapses to compact width and back, writing `.detailOnly` on
    /// the way; taking that would leave the sidebar hidden on return.
    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding(get: {
            if isNarrow { return path.isEmpty || overlaySidebarShown ? .all : .detailOnly }
            return sidebarHidden ? .detailOnly : .all
        }, set: { visibility in
            guard horizontalSizeClass == .regular, scenePhase == .active else { return }
            if isNarrow {
                overlaySidebarShown = visibility != .detailOnly
            } else {
                sidebarHidden = visibility == .detailOnly
            }
        })
    }

    /// Too narrow for the sidebar and a comfortable card side by side:
    /// taller than wide, or under the sidebar plus 440 pt. The size is
    /// inside the safe area, so a landscape Duo measures about 880 pt.
    private var isNarrow: Bool {
        splitSize.width > 0 && (splitSize.height > splitSize.width || splitSize.width < 760)
    }

    // MARK: History

    private func isAvailable(_ route: BoardRoute) -> Bool {
        switch route {
        case .card(let id): fleet.entry(cardId: id) != nil
        case .conversation(let conversation): fleet.entry(cardId: conversation.cardId) != nil
        }
    }

    private var canGoBack: Bool { history.canGoBack(from: path.first, isAvailable: isAvailable) }
    private var canGoForward: Bool { history.canGoForward(from: path.first, isAvailable: isAvailable) }

    private func goBack() {
        guard let route = history.back(from: path.first, isAvailable: isAvailable) else { return }
        isWalkingHistory = true
        path = [route]
    }

    private func goForward() {
        guard let route = history.forward(from: path.first, isAvailable: isAvailable) else { return }
        isWalkingHistory = true
        path = [route]
    }

    /// Back and Forward through the opened cards. Beside the sidebar they
    /// show as a pair, greyed when there is nowhere to go. In a single
    /// stack (an iPhone, a folded Duo) the bar's own back already leads to
    /// the board, so a second back chevron would read as the same button:
    /// only Forward shows there, and only when there is somewhere to go.
    /// Cmd+[ walks back in both.
    @ToolbarContentBuilder private var historyButtons: some ToolbarContent {
        if horizontalSizeClass == .regular {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Back", systemImage: "chevron.backward", action: goBack)
                    .disabled(!canGoBack)
                    .keyboardShortcut("[", modifiers: .command)
                    .accessibilityIdentifier("historyBack")
                Button("Forward", systemImage: "chevron.forward", action: goForward)
                    .disabled(!canGoForward)
                    .keyboardShortcut("]", modifiers: .command)
                    .accessibilityIdentifier("historyForward")
            }
        } else {
            if canGoForward {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Forward", systemImage: "chevron.forward", action: goForward)
                        .keyboardShortcut("]", modifiers: .command)
                        .accessibilityIdentifier("historyForward")
                }
            }
        }
    }

    /// Cmd+[ in a single stack, where no Back button shows.
    @ViewBuilder private var hiddenBackShortcut: some View {
        if horizontalSizeClass != .regular {
            Button("Previous card", action: goBack)
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!canGoBack)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    /// The board is out of sight under an open card: only in a single stack.
    private var isCovered: Bool {
        !path.isEmpty && horizontalSizeClass != .regular
    }

    /// What the sidebar selects: the first screen over the board.
    private var selection: Binding<BoardRoute?> {
        Binding(get: { path.first }, set: { route in
            if route != nil && route != path.first { pickedInSidebar = true }
            path = route.map { [$0] } ?? []
        })
    }

    /// The screens pushed over the selected one in the detail column.
    private var detailPath: Binding<[BoardRoute]> {
        Binding(get: { Array(path.dropFirst()) }, set: { rest in
            if let first = path.first { path = [first] + rest }
        })
    }

    @ViewBuilder private var detailRoot: some View {
        if let route = path.first {
            destination(route, isRoot: true)
                .id(route)
        } else {
            ContentUnavailableView("No card open", systemImage: "sidebar.left",
                                   description: Text("Pick a card on the board to see its chat and terminal."))
                .accessibilityIdentifier("noCardOpen")
        }
    }

    @ViewBuilder private func destination(_ route: BoardRoute, isRoot: Bool = false) -> some View {
        switch route {
        case .card(let id):
            FleetCardScreen(cardId: id, fleet: fleet)
        case .conversation(let conversation):
            // Opened from the board, the conversation is the detail column's
            // root, where dismiss has nothing to pop; closing it clears the
            // selection instead.
            FleetConversationScreen(route: conversation, fleet: fleet,
                                    onClose: isRoot ? { path = [] } : nil)
        }
    }

    @ViewBuilder private var attentionSection: some View {
        let count = fleet.attention.count
        if count > 0 {
            Section {
                AttentionBanner(count: count) {
                    attentionFocus = nil
                    showAttention = true
                }
            }
        }
    }

    @ViewBuilder private func conversationMenu(entry: FleetCard, conversation: RemoteConversation) -> some View {
        let model = ConversationModel(cardId: entry.card.id, id: conversation.id, board: entry.master)
        let reachable = entry.master.client != nil && entry.master.isOnline
        Button("Rename", systemImage: "pencil") {
            newConversationTitle = conversation.title ?? ""
            renameTarget = model
            renamingConversation = true
        }
        .disabled(!reachable)
        .accessibilityIdentifier("conversationRename")
        Button(conversation.unread ? "Mark as Read" : "Mark as Unread",
               systemImage: conversation.unread ? "envelope.open" : "envelope.badge") {
            let markUnread = !conversation.unread
            Task {
                do {
                    if markUnread { try await model.markUnread() } else { try await model.setRead() }
                } catch {
                    conversationError = "Could not mark the conversation \(markUnread ? "unread" : "read"): \(error.localizedDescription)"
                }
            }
        }
        .disabled(!reachable)
        .accessibilityIdentifier("conversationToggleRead")
        Button("Archive", systemImage: "archivebox", role: .destructive) {
            Task {
                do {
                    try await model.archive()
                } catch {
                    conversationError = "Could not archive the conversation: \(error.localizedDescription)"
                }
            }
        }
        .disabled(!reachable)
        .accessibilityIdentifier("conversationArchive")
    }

    /// Renames through the card's master; the row takes the new title at once.
    private func renameConversation() {
        guard let model = renameTarget else { return }
        let title = newConversationTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        Task {
            do {
                try await model.rename(title)
            } catch {
                conversationError = "Could not rename the conversation: \(error.localizedDescription)"
            }
        }
    }

    private func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for master in fleet.masters { group.addTask { await master.refresh() } }
        }
    }

    private var title: String {
        single?.machineName ?? "Kanban Code"
    }

    /// Every master refused this phone.
    private var refusedMessage: String? {
        let messages = fleet.masters.compactMap { master -> String? in
            if case .refused(let message) = master.link { return message }
            return nil
        }
        return !fleet.masters.isEmpty && messages.count == fleet.masters.count ? messages.first : nil
    }

    @ViewBuilder private var content: some View {
        if let message = refusedMessage {
            ContentUnavailableView {
                Label("Pairing no longer valid", systemImage: "lock.slash")
            } description: {
                Text("\(message)\nAdd this device again in Settings > Remote Control on the Mac, then pair.")
            } actions: {
                Button("Pair again") { showAddMac = true }
                    .buttonStyle(.borderedProminent)
            }
        } else if fleet.hasBoard {
            let sections = covered?.sections ?? sections(of: fleet.cards)
            let olderCards = covered?.older ?? olderRows
            let conversations = covered?.conversations ?? conversationHits
            if sections.isEmpty && fleet.isMulti && search.isEmpty {
                List { machineStatusSection }
                    .listStyle(.insetGrouped)
            } else if sections.isEmpty && conversations.isEmpty
                        && (!isSearching || (olderCards.isEmpty && older.phase == .loaded)) {
                if search.isEmpty {
                    ContentUnavailableView {
                        Label("No cards", systemImage: "rectangle.stack")
                    } description: {
                        Text("Start a task and it runs on one of your machines.")
                    } actions: {
                        Button("New task") { showNewTask = true }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                ScrollViewReader { proxy in
                    List(selection: selection) {
                        attentionSection
                        machineStatusSection
                        if isSearching && !conversations.isEmpty { conversationSection(conversations) }
                        ForEach(sections, id: \.id) { section in
                            Section {
                                let collapsed = search.isEmpty && !expandedSections.contains(section.id)
                                    && section.cards.count > Self.columnPreviewCount
                                ForEach(collapsed ? Array(section.cards.prefix(Self.columnPreviewCount)) : section.cards) { entry in
                                    NavigationLink(value: BoardRoute.card(entry.card.id)) {
                                        CardRow(card: entry.card, showsColumn: Self.mixedSectionIDs.contains(section.id),
                                                machine: fleet.showsMachines ? entry.machineName : nil,
                                                machineOffline: !entry.master.isOnline)
                                    }
                                    .contextMenu { CardActionsMenu(entry: entry, controller: actions) }
                                    .accessibilityIdentifier("card-\(entry.card.id)")
                                    .id(SidebarReveal.cardRowId(entry.card.id))
                                    // Its conversations, nested under it. One opens
                                    // straight from the board, so back lands there.
                                    ForEach(entry.card.conversations) { conversation in
                                        Button {
                                            ConversationReadHoldStore.opened(board: entry.master, cardId: entry.card.id, id: conversation.id)
                                            openFromSidebar(.conversation(ConversationRoute(cardId: entry.card.id, id: conversation.id)))
                                        } label: {
                                            ConversationRow(conversation: conversation)
                                        }
                                        .tint(.primary)
                                        .contextMenu { conversationMenu(entry: entry, conversation: conversation) }
                                        .accessibilityIdentifier("conversation-\(entry.card.id)-\(conversation.id)")
                                        .id(SidebarReveal.conversationRowId(cardId: entry.card.id, conversationId: conversation.id))
                                    }
                                }
                                if search.isEmpty && section.cards.count > Self.columnPreviewCount {
                                    Button {
                                        withAnimation {
                                            if collapsed { expandedSections.insert(section.id) } else { expandedSections.remove(section.id) }
                                        }
                                    } label: {
                                        Text(collapsed ? "Show all \(section.cards.count)" : "Show fewer")
                                            .font(.subheadline.weight(.medium))
                                    }
                                    .accessibilityIdentifier("showAll-\(section.id)")
                                }
                            } header: {
                                HStack {
                                    Text(section.title)
                                    Spacer()
                                    Text("\(section.cards.count)")
                                        .monospacedDigit()
                                }
                            }
                        }
                        if isSearching { olderSection(olderCards) }
                    }
                    .listStyle(.insetGrouped)
                    // Land on the open card or conversation whenever the sidebar
                    // comes into sight or the open one changes.
                    .onAppear { reveal(proxy, animated: false) }
                    .onChange(of: path.first) { _, _ in
                        if pickedInSidebar {
                            pickedInSidebar = false
                        } else {
                            reveal(proxy, animated: true)
                        }
                    }
                    .onChange(of: isCovered) { _, isCovered in
                        if !isCovered { reveal(proxy, animated: false) }
                    }
                    .onChange(of: overlaySidebarShown) { _, shown in
                        if shown { reveal(proxy, animated: false) }
                    }
                    .onChange(of: sidebarHidden) { _, hidden in
                        if !hidden { reveal(proxy, animated: false) }
                    }
                    // Leaving a search lands on the card opened from it.
                    .onChange(of: search.isEmpty) { _, isEmpty in
                        if isEmpty { reveal(proxy, animated: false) }
                    }
                }
            }
        } else if let error = fleet.masters.compactMap(\.loadError).first {
            ContentUnavailableView {
                Label("Cannot reach \(single?.server.name ?? "any machine")", systemImage: "wifi.exclamationmark")
            } description: {
                Text("\(error)\n\nCheck that the machine is on, Remote Control is on in its Settings, and this phone is on the same tailnet.")
            } actions: {
                Button("Try again") { Task { await refreshAll() } }
                    .buttonStyle(.borderedProminent)
                Button("Machines") { showMachines = true }
            }
        } else {
            ProgressView("Loading board")
        }
    }

    /// Opens a row's screen from a tap in the sidebar, where the row is in sight.
    private func openFromSidebar(_ route: BoardRoute) {
        if route != path.first { pickedInSidebar = true }
        path = [route]
    }

    /// Scrolls the sidebar to the open card or conversation (the one just
    /// closed, back on the board of an iPhone), showing all of its section
    /// first when it sits past the "Show all" limit. Never while an open
    /// card covers the list: changing a covered list crashes UIKit.
    private func reveal(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !isCovered, let route = path.first ?? lastRoute else { return }
        let sections = sections(of: fleet.cards).map { section in
            SidebarReveal.Section(id: section.id, cards: section.cards.map {
                SidebarReveal.Card(id: $0.card.id, conversationIds: $0.card.conversations.map(\.id))
            })
        }
        guard let plan = SidebarReveal.plan(
            for: route, sections: sections, expanded: expandedSections,
            previewCount: Self.columnPreviewCount, collapses: search.isEmpty,
            foundConversations: conversationHits.map { ($0.entry.cardId, $0.entry.conversation.id) },
            olderCardIds: olderRows.map(\.card.id)
        ) else { return }
        if let section = plan.expand { expandedSections.insert(section) }
        Task { @MainActor in
            // After the list lays out the rows just shown and a sidebar that
            // is sliding in, then once more for row heights it only
            // estimated the first time.
            try? await Task.sleep(for: .milliseconds(60))
            if animated {
                withAnimation { proxy.scrollTo(plan.rowId, anchor: .center) }
            } else {
                proxy.scrollTo(plan.rowId, anchor: .center)
            }
            try? await Task.sleep(for: .milliseconds(450))
            guard !isCovered, (path.first ?? lastRoute) == route else { return }
            proxy.scrollTo(plan.rowId, anchor: .center)
        }
    }

    private var isSearching: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What the masters found that the board above does not show, narrowed
    /// to the project filter.
    private var olderRows: [FleetCard] {
        let onBoard = fleet.boardCardIds
        let filterName = filteredProjectName
        return older.results.filter { entry in
            guard !onBoard.contains(entry.id) else { return false }
            let card = entry.card
            return projectFilter.isEmpty || card.projectPath == projectFilter
                || (card.projectName != nil && card.projectName == filterName)
        }
    }

    /// Conversations of the cards the phone holds that match the search, by
    /// their title or last message, narrowed to the project filter.
    private var conversationHits: [ConversationSearch.Hit] {
        guard isSearching else { return [] }
        let filterName = filteredProjectName
        var titles: [String: String] = [:]
        var lists: [String: [RemoteConversation]] = [:]
        for entry in fleet.cards where !entry.card.conversations.isEmpty {
            let card = entry.card
            if !projectFilter.isEmpty, card.projectPath != projectFilter, card.projectName == nil || card.projectName != filterName {
                continue
            }
            titles[card.id] = card.title
            lists[card.id] = card.conversations
        }
        return ConversationSearch.search(ConversationSearch.entries(conversations: lists, cardTitles: titles),
                                         query: CardSearchQuery(search), limit: 50)
    }

    private func conversationSection(_ hits: [ConversationSearch.Hit]) -> some View {
        Section {
            ForEach(hits) { hit in
                Button {
                    if let owner = fleet.entry(cardId: hit.entry.cardId)?.master {
                        ConversationReadHoldStore.opened(board: owner, cardId: hit.entry.cardId, id: hit.entry.conversation.id)
                    }
                    openFromSidebar(.conversation(ConversationRoute(cardId: hit.entry.cardId, id: hit.entry.conversation.id)))
                } label: {
                    ConversationSearchRow(hit: hit)
                }
                .tint(.primary)
                .accessibilityIdentifier("found-conversation-\(hit.entry.cardId)-\(hit.entry.conversation.id)")
                .id(SidebarReveal.foundConversationRowId(cardId: hit.entry.cardId, conversationId: hit.entry.conversation.id))
            }
        } header: {
            HStack {
                Text("Conversations")
                Spacer()
                Text("\(hits.count)")
                    .monospacedDigit()
            }
        }
    }

    /// Archived, All Sessions and older Done cards that match the search.
    private func olderSection(_ cards: [FleetCard]) -> some View {
        Section {
            ForEach(cards) { entry in
                NavigationLink(value: BoardRoute.card(entry.card.id)) {
                    CardRow(card: entry.card, showsColumn: true,
                            machine: fleet.showsMachines ? entry.machineName : nil,
                            machineOffline: !entry.master.isOnline)
                }
                .contextMenu { CardActionsMenu(entry: entry, controller: actions) }
                .accessibilityIdentifier("older-\(entry.card.id)")
                .id(SidebarReveal.olderRowId(entry.card.id))
            }
            switch older.phase {
            case .loading:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Searching older cards")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("olderLoading")
            case .failed:
                Label("Could not search older cards", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("olderFailed")
            case .loaded where cards.isEmpty:
                Text("No archived or older card matches")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("olderEmpty")
            case .loaded, .idle:
                EmptyView()
            }
        } header: {
            HStack {
                Text("Archived and older")
                Spacer()
                if older.phase == .loaded {
                    Text(older.truncated ? "\(cards.count)+" : "\(cards.count)")
                        .monospacedDigit()
                }
            }
        } footer: {
            if older.phase == .loaded {
                Text(OlderSearchNote.text(truncated: older.truncated, unreachable: older.unreachable))
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showMachines = true
            } label: {
                Label("Machines", systemImage: fleet.masters.allSatisfy(\.isOnline) ? "desktopcomputer" : "desktopcomputer.trianglebadge.exclamationmark")
            }
            .accessibilityIdentifier("machinesMenu")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if !projects.isEmpty {
                    Picker("Project", selection: $projectFilter) {
                        Text("All projects").tag("")
                        ForEach(projects) { project in
                            Text(project.name).tag(project.name)
                        }
                    }
                }
                Section {
                    Toggle("Hide cards agents created", systemImage: "person.crop.circle", isOn: $hidesAgentCards)
                        .accessibilityIdentifier("hideAgentCards")
                }
                Section {
                    Button("Archived cards", systemImage: "archivebox") { showArchived = true }
                        .accessibilityIdentifier("showArchived")
                }
            } label: {
                Label("Board", systemImage: projectFilter.isEmpty && !hidesAgentCards
                      ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            }
            .disabled(fleet.onlineMasters.isEmpty && projects.isEmpty)
            .accessibilityIdentifier("boardMenu")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                showNewTask = true
            } label: {
                Label("New task", systemImage: "plus")
            }
            .disabled(fleet.onlineMasters.allSatisfy { $0.board == nil })
            .accessibilityIdentifier("newTask")
        }
    }

    private func linkText(_ master: BoardModel) -> String {
        switch master.link {
        case .connecting: "Connecting"
        case .live: "Live"
        case .reconnecting(let retryIn): "Offline, retrying in \(Int(retryIn))s"
        case .refused: "Refused"
        case .offline: "Preview"
        }
    }

    private var subtitle: String {
        let status: String
        if let single {
            status = linkText(single)
        } else {
            let online = fleet.masters.filter(\.isOnline).count
            status = online == fleet.masters.count ? "\(online) machines live" : "\(online) of \(fleet.masters.count) machines live"
        }
        guard let name = filteredProjectName else { return status }
        return "\(status) · \(name)"
    }

    private var projects: [RemoteProject] { fleet.projects }

    private var downMasters: [BoardModel] {
        fleet.isMulti ? fleet.orderedMasters.filter { !$0.isOnline } : []
    }

    private var filteredProjectName: String? {
        guard !projectFilter.isEmpty else { return nil }
        return projects.first { $0.name == projectFilter || $0.path == projectFilter }?.name
            ?? URL(fileURLWithPath: projectFilter).lastPathComponent
    }

    /// A row per master that is not live, when there are several: its cards
    /// stay on the board as last seen.
    @ViewBuilder private var machineStatusSection: some View {
        let down = covered?.down ?? downMasters
        if !down.isEmpty {
            Section {
                ForEach(down, id: \.server.id) { master in
                    Button { showMachines = true } label: {
                        MachineStatusLine(master: master)
                    }
                    .tint(.primary)
                    .accessibilityIdentifier("machineDown-\(master.machineName)")
                }
            }
        }
    }

    private static let pinnedSectionID = "pinned"
    private static let liveSectionID = "live"
    /// Sections whose cards come from several columns, so each row names its own.
    private static let mixedSectionIDs: Set<String> = [pinnedSectionID, liveSectionID]

    private struct BoardSection {
        let id: String
        let title: String
        let cards: [FleetCard]
    }

    /// Pinned cards first, in the Mac's pinned order, then live sessions
    /// whatever their column (busy ones on top), then the columns without
    /// them, Backlog last. The Mac sidebar lists cards the same way.
    private func sections(of entries: [FleetCard]) -> [BoardSection] {
        // The same rule as the masters' search: every word, any field.
        let query = CardSearchQuery(search)
        let filterName = filteredProjectName
        // A search looks through every card, the ones agents created too.
        let hidesAgentCards = hidesAgentCards && !isSearching
        let visible = entries.filter { entry in
            let card = entry.card
            guard !card.archived else { return false }
            if hidesAgentCards, card.origin == .agent { return false }
            if !projectFilter.isEmpty, card.projectPath != projectFilter, card.projectName == nil || card.projectName != filterName {
                return false
            }
            return query.matches(card, extra: fleet.showsMachines ? [entry.machineName] : [])
        }
        func recent(_ a: FleetCard, _ b: FleetCard) -> Bool {
            (a.card.lastActivity ?? a.card.updatedAt) > (b.card.lastActivity ?? b.card.updatedAt)
        }
        // A card of a machine that is off shows in its column, not as live.
        func isLive(_ entry: FleetCard) -> Bool { entry.card.isLive && entry.master.isOnline }
        var out: [BoardSection] = []
        let pinned = visible.filter { $0.card.pinned && $0.card.parentCardId == nil }
            .sorted { RemoteCard.pinnedBefore($0.card, $1.card) }
        if !pinned.isEmpty { out.append(BoardSection(id: Self.pinnedSectionID, title: "Pinned", cards: pinned)) }
        let pinnedIds = Set(pinned.map(\.id))
        let live = visible.filter { isLive($0) && !pinnedIds.contains($0.id) }.sorted { a, b in
            a.card.isBusy != b.card.isBusy ? a.card.isBusy : recent(a, b)
        }
        if !live.isEmpty { out.append(BoardSection(id: Self.liveSectionID, title: "Live", cards: live)) }
        let rest = visible.filter { !isLive($0) && !pinnedIds.contains($0.id) }
        for column in RemoteColumn.phoneOrder {
            let cards = rest.filter { $0.card.column == column }.sorted(by: recent)
            if !cards.isEmpty { out.append(BoardSection(id: column.rawValue, title: column.displayName, cards: cards)) }
        }
        return out
    }
}

/// A screen pushed over the board.
enum BoardRoute: Hashable {
    case card(String)
    case conversation(ConversationRoute)
}

/// What the footer of search results from the masters says.
enum OlderSearchNote {
    static func text(truncated: Bool, unreachable: [String]) -> String {
        var parts: [String] = []
        if truncated { parts.append("More cards match. Type more to narrow it down.") }
        if !unreachable.isEmpty {
            parts.append("No answer from \(unreachable.joined(separator: ", ")), so its older cards may be missing.")
        }
        return parts.joined(separator: " ")
    }
}

#Preview("Board") {
    BoardScreen(fleet: FleetModel(preview: [BoardModel(preview: PreviewData.board)]))
        .environment(ServerStore())
        .environment(PairingCoordinator())
}

#Preview("Two machines") {
    BoardScreen(fleet: FleetModel(preview: [BoardModel(preview: PreviewData.board),
                                            BoardModel(preview: PreviewData.boxBoard, name: "rchaves-platform", online: false)]))
        .environment(ServerStore())
        .environment(PairingCoordinator())
}

private extension View {
    /// Narrow, the sidebar lies over the card, as on an iPad in portrait;
    /// wide, the two share the display.
    @ViewBuilder
    func sidebarOverCard(_ isNarrow: Bool) -> some View {
        if isNarrow {
            navigationSplitViewStyle(.prominentDetail)
        } else {
            navigationSplitViewStyle(.balanced)
        }
    }
}
