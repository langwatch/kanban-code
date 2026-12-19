import SwiftUI
import KanbanCodeRemoteKit

/// A conversation of a card of the merged board, through the master that
/// owns the card.
struct FleetConversationScreen: View {
    let route: ConversationRoute
    let fleet: FleetModel
    /// Closes the conversation where dismiss cannot, as the root of a stack.
    var onClose: (() -> Void)?

    var body: some View {
        if let entry = fleet.entry(cardId: route.cardId) {
            ConversationScreen(route: route, board: entry.master, onClose: onClose)
                .id(entry.master.server.id)
        } else {
            ContentUnavailableView("Card not found", systemImage: "questionmark.square.dashed",
                                   description: Text("It may have been deleted on its machine."))
        }
    }
}

/// One conversation of a card: the human's messages and the agent's
/// replies to them, and a composer that sends to the card's session with
/// the conversation named.
struct ConversationScreen: View {
    let board: BoardModel
    private let focusesComposer: Bool
    @State private var model: ConversationModel
    @State private var draft: ComposerDraft
    @State private var sendError: String?
    @State private var actionError: String?
    @State private var sentCount = 0
    @State private var isResuming = false
    @State private var renaming = false
    @State private var newTitle = ""
    @FocusState private var composerFocused: Bool
    @Environment(\.dismiss) private var dismiss
    private let onClose: (() -> Void)?

    private static let bottomID = "conversation-bottom"

    init(route: ConversationRoute, board: BoardModel, model: ConversationModel? = nil, onClose: (() -> Void)? = nil) {
        self.board = board
        self.onClose = onClose
        focusesComposer = route.focusesComposer
        _model = State(initialValue: model ?? ConversationModel(cardId: route.cardId, id: route.id, board: board))
        // Its own draft, apart from the card's main chat.
        _draft = State(initialValue: board.client == nil
                       ? ComposerDraft(preview: "")
                       : ComposerDraft(server: board.server.id, cardId: "\(route.cardId)#conversation-\(route.id)"))
    }

    private var card: RemoteCard? { board.card(id: model.cardId) }

    /// The summary the board carries, which changes when the agent writes.
    private var summary: RemoteConversation? {
        card?.conversations.first { $0.id == model.id }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let quote = model.conversation?.quote, !quote.isEmpty {
                        QuotedMessage(text: quote, fromHuman: model.conversation?.quotesHuman == true,
                                      reply: model.conversation?.quoteReply)
                    }
                    ForEach(model.shown) { message in
                        ConversationMessageView(message: message, pendingImages: model.pendingImages[message.id] ?? [],
                                                loadImage: { index in try await model.image(messageId: message.id, index: index) })
                            .id(message.id)
                    }
                    if let paused = card?.pausedLine() {
                        UsageLimitIndicator(text: paused)
                    } else if model.isWorking(cardBusy: card?.isBusy == true) {
                        WorkingIndicator()
                            .accessibilityIdentifier("conversationWorking")
                    }
                    Color.clear
                        .frame(height: 12)
                        .id(Self.bottomID)
                }
                .padding(.horizontal)
                .padding(.top, 12)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { composerFocused = false })
                .environment(\.selectableTextTap) { composerFocused = false }
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .overlay { emptyState }
            .onChange(of: model.shown.last?.id) { _, _ in
                withAnimation(.snappy) { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomBar
                .background(Color(.systemBackground))
        }
        .task {
            guard focusesComposer else { return }
            // After the push, so the keyboard comes up with the screen in place.
            try? await Task.sleep(for: .milliseconds(450))
            composerFocused = true
        }
        .navigationTitle(model.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sensoryFeedback(.success, trigger: sentCount)
        // Shown anew: a mark unread from before no longer holds.
        .onAppear { model.opened() }
        .refreshable { await model.refresh() }
        // Board events carry the summary: a reply, a title, a read on
        // another device.
        .task(id: summary) { await model.refresh() }
        .task {
            // Between board events, while it is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await model.refresh()
            }
        }
        .alert("Rename conversation", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
                .accessibilityIdentifier("conversationTitleField")
            Button("Cancel", role: .cancel) {}
            Button("Rename") { rename() }
                .accessibilityIdentifier("conversationRenameConfirm")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    @ViewBuilder private var emptyState: some View {
        if model.shown.isEmpty && model.conversation?.quote == nil {
            if let error = model.error {
                ContentUnavailableView {
                    Label("Cannot load the conversation", systemImage: "exclamationmark.bubble")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try again") { Task { await model.refresh() } }
                }
            } else if model.loadedOnce || board.client == nil {
                ContentUnavailableView("New conversation", systemImage: "bubble.left.and.text.bubble.right",
                                       description: Text("Messages here go to the same session, under this topic."))
            } else {
                ProgressView()
            }
        }
    }

    private func startRename() {
        newTitle = model.conversation?.title ?? ""
        renaming = true
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        // The title renames the conversation on a tap or a hold.
        ToolbarItem(placement: .principal) {
            Button(action: startRename) {
                Text(model.title)
                    .font(.headline)
                    .lineLimit(1)
            }
            .tint(.primary)
            .disabled(board.client == nil || !board.isOnline)
            .accessibilityHint("Renames the conversation")
            .accessibilityIdentifier("conversationTitle")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("Rename", systemImage: "pencil", action: startRename)
                .accessibilityIdentifier("conversationRename")
                Button(model.conversation?.unread == true ? "Mark as Read" : "Mark as Unread",
                       systemImage: model.conversation?.unread == true ? "envelope.open" : "envelope.badge",
                       action: toggleRead)
                    .accessibilityIdentifier("conversationToggleRead")
                if model.conversation?.archived == true {
                    Button("Unarchive", systemImage: "tray.and.arrow.up") { unarchive() }
                        .accessibilityIdentifier("conversationUnarchive")
                } else {
                    Button("Archive", systemImage: "archivebox", role: .destructive) { archive() }
                        .accessibilityIdentifier("conversationArchive")
                }
            } label: {
                Label("Conversation", systemImage: "ellipsis.circle")
            }
            .disabled(board.client == nil || !board.isOnline)
            .accessibilityIdentifier("conversationMenu")
        }
    }

    @ViewBuilder private var bottomBar: some View {
        VStack(spacing: 6) {
            if let sendError {
                Label(sendError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("conversationSendError")
            }
            if let card, card.isLive, card.sessionStatus?.kind != .machine {
                PromptComposer(card: card, board: board, draft: draft, conversation: model.id, sendError: $sendError,
                               focused: $composerFocused, maxLines: 6, onInterrupt: interrupt, onSent: { text, images, id in
                                   sentCount += 1
                                   model.interacted()
                                   model.appendPending(text, images: images, id: id)
                                   Task { await model.refresh() }
                               }) {
                    EmptyView()
                }
            } else {
                HStack {
                    Text(card?.sessionStatus?.text ?? "Session not running")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if card != nil, card?.sessionStatus == nil || card?.sessionStatus?.canResume == true {
                        Button("Resume", systemImage: "play.fill", action: resume)
                            .buttonStyle(.borderedProminent)
                            .disabled(isResuming || board.client == nil)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func interrupt() {
        guard let client = board.client else { return }
        Task {
            do {
                try await client.interrupt(cardId: model.cardId)
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    /// Unread stays while it is open, until it is opened again or sent in.
    private func toggleRead() {
        let markUnread = model.conversation?.unread != true
        Task {
            do {
                if markUnread { try await model.markUnread() } else { try await model.setRead() }
            } catch {
                actionError = "Could not mark the conversation \(markUnread ? "unread" : "read"): \(error.localizedDescription)"
            }
        }
    }

    private func rename() {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != model.conversation?.title else { return }
        Task {
            do {
                try await model.rename(title)
            } catch {
                actionError = "Could not rename the conversation: \(error.localizedDescription)"
            }
        }
    }

    private func archive() {
        Task {
            do {
                try await model.archive()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                if let onClose { onClose() } else { dismiss() }
            } catch {
                actionError = "Could not archive the conversation: \(error.localizedDescription)"
            }
        }
    }

    private func unarchive() {
        Task {
            do {
                try await model.setArchived(false)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                actionError = "Could not unarchive the conversation: \(error.localizedDescription)"
            }
        }
    }

    private func resume() {
        guard let client = board.client, !isResuming else { return }
        isResuming = true
        Task {
            defer { isResuming = false }
            do {
                board.upsert(try await client.resume(cardId: model.cardId))
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

/// A message of a conversation, drawn as Main draws its messages. The
/// human's images show over the bubble: the ones attached here while the
/// message is pending, then the ones the master keeps, fetched from it.
struct ConversationMessageView: View {
    let message: RemoteConversationMessage
    var pendingImages: [Data] = []
    /// The bytes of the message's image at an index, from the master.
    var loadImage: ((Int) async throws -> Data)?

    var body: some View {
        if message.isNotice {
            notice
        } else {
            bubble
        }
    }

    /// Kanban's notice that the agent could not answer: a line of its own
    /// with a warning sign, not a bubble, so it never reads as the agent's.
    private var notice: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message.text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.1)))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("conversationNotice")
    }

    private var bubble: some View {
        VStack(alignment: message.role == .human ? .trailing : .leading, spacing: 6) {
            if message.role == .human, !pendingImages.isEmpty || !(message.images ?? []).isEmpty {
                images
            }
            if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MessageView(message: RemoteMessage(id: message.id, role: message.role == .human ? .user : .assistant,
                                                   text: message.text, at: message.at))
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .human ? .trailing : .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private var identifier: String {
        if message.role == .agent { return "conversationAgent" }
        return message.id.hasPrefix("pending-") ? "conversationPending" : "conversationHuman"
    }

    @ViewBuilder private var images: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 48)
            if !pendingImages.isEmpty {
                ForEach(Array(pendingImages.enumerated()), id: \.offset) { _, data in
                    Group {
                        if let ui = UIImage(data: data) {
                            Image(uiImage: ui).resizable().scaledToFill()
                        } else {
                            Color(.tertiarySystemFill)
                        }
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .opacity(0.5)
                    .accessibilityIdentifier("conversationPendingImage")
                }
            } else {
                ForEach(Array((message.images ?? []).enumerated()), id: \.offset) { index, _ in
                    RemoteImageThumbnail(load: loadImage.map { load in { try await load(index) } }, identifier: "conversationImage")
                }
            }
        }
    }
}

/// The message a conversation continues from, at its top: an agent
/// message, or one of the human's with the agent's reply to it.
struct QuotedMessage: View {
    let text: String
    var fromHuman = false
    var reply: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            QuotedPart(label: fromHuman ? "Continued from your message" : "Continued from",
                       systemImage: "arrowshape.turn.up.left", text: text)
            if fromHuman, let reply, !reply.isEmpty {
                QuotedPart(label: "and the reply", systemImage: "arrowshape.turn.up.right", text: reply)
                    .accessibilityIdentifier("conversationQuoteReply")
            }
        }
        .padding(.leading, 12)
        .padding(.vertical, 8)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.orange.opacity(0.7))
                .frame(width: 3)
        }
        .background(Color(.secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversationQuote")
    }
}

/// A label and a quoted text, cut after 600 characters until asked.
private struct QuotedPart: View {
    let label: String
    let systemImage: String
    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(label, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            MarkdownText(text: expanded || text.count <= 600 ? text : String(text.prefix(600)) + "…")
            if text.count > 600 {
                Button(expanded ? "Show less" : "Show all") {
                    withAnimation(.snappy) { expanded.toggle() }
                }
                .font(.caption.weight(.medium))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A conversation listed under its card: its title, bold while unread, and
/// a preview of its last message.
struct ConversationRow: View {
    let conversation: RemoteConversation

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.displayTitle)
                    .font(.subheadline.weight(conversation.unread ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let preview = conversation.preview, !preview.isEmpty {
                    Text(preview)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Text(conversation.updatedAt.relativeShort)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize()
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.leading, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = ["Conversation", conversation.displayTitle]
        if conversation.unread { parts.append("unread") }
        if let preview = conversation.preview, !preview.isEmpty { parts.append(preview) }
        return parts.joined(separator: ", ")
    }
}

#Preview("Conversation") {
    let board = BoardModel(preview: PreviewData.board)
    let detail = PreviewData.conversationDetail
    NavigationStack {
        ConversationScreen(route: ConversationRoute(cardId: "c1", id: detail.conversation.id), board: board,
                           model: ConversationModel(preview: detail, cardId: "c1", board: board))
    }
}

/// A conversation found by the board's search: its title, the card it
/// belongs to, whether it is unread and when it last had a message.
struct ConversationSearchRow: View {
    let hit: ConversationSearch.Hit

    private var conversation: RemoteConversation { hit.entry.conversation }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.displayTitle)
                    .font(.body.weight(conversation.unread ? .semibold : .regular))
                    .foregroundStyle(conversation.title == nil ? .secondary : .primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if conversation.unread {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 7, height: 7)
                    }
                    Text(hit.entry.cardTitle)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if !hit.inTitle, let preview = conversation.preview, !preview.isEmpty {
                    Text(preview)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Text(conversation.updatedAt.relativeShort)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize()
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = ["Conversation", conversation.displayTitle, "in", hit.entry.cardTitle]
        if conversation.unread { parts.append("unread") }
        return parts.joined(separator: ", ")
    }
}
