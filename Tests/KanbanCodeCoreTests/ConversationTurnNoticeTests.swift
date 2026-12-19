import Foundation
import KanbanCodeRemoteKit
import Testing

@testable import KanbanCodeCore

private final class QuietTmux: TmuxManagerPort, @unchecked Sendable {
    func listSessions() async throws -> [TmuxSession] { [] }
    func createSession(name: String, path: String, command: String?) async throws {}
    func killSession(name: String) async throws {}
    func findSessionForWorktree(sessions: [TmuxSession], worktreePath: String, branch: String?) -> TmuxSession? { nil }
    func sendPrompt(to sessionName: String, text: String) async throws {}
    func pastePrompt(to sessionName: String, text: String) async throws {}
    func pasteText(to sessionName: String, text: String) async throws {}
    func submitPrompt(to sessionName: String) async throws {}
    func capturePane(sessionName: String) async throws -> String { "" }
    func sendBracketedPaste(to sessionName: String) async throws {}
    func isAvailable() async -> Bool { true }
}

@Suite("Conversations: notice when the agent could not answer")
struct ConversationTurnNoticeTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let amsterdam = TimeZone(identifier: "Europe/Amsterdam")!
    static let britishEnglish = Locale(identifier: "en_GB")
    static let human = RemoteConversationMessage(id: "msg_h", role: .human, text: "Continue", at: now.addingTimeInterval(-30))

    struct DetectionCase: CustomTestStringConvertible, Sendable {
        let name: String
        var message = ConversationTurnNoticeTests.human
        var error: RushTurnError?
        var limit: RemoteUsageLimit?
        var stopped = false
        let expected: ConversationTurnNotice.Failure?
        var testDescription: String { name }
    }

    static let detectionCases: [DetectionCase] = [
        .init(name: "a turn that failed after the message", error: .init(text: "API Error: 529 overloaded", at: now.addingTimeInterval(-10)),
              expected: .failed("API Error: 529 overloaded")),
        .init(name: "an error left from a turn before the message", error: .init(text: "log in to continue: x", at: now.addingTimeInterval(-60)),
              expected: nil),
        .init(name: "an error from a rush that gives no time", error: .init(text: "boom", at: nil), expected: nil),
        .init(name: "a usage limit that holds", limit: .init(window: "five_hour", resetsAt: now.addingTimeInterval(3600)),
              expected: .usageLimit(.init(window: "five_hour", resetsAt: now.addingTimeInterval(3600)))),
        .init(name: "a usage limit that lifted", limit: .init(window: "five_hour", resetsAt: now.addingTimeInterval(-1)), expected: nil),
        .init(name: "a session that stopped", stopped: true, expected: .stopped),
        .init(name: "the error wins over the limit and the stop",
              error: .init(text: "boom", at: now.addingTimeInterval(-5)), limit: .init(window: "five_hour"), stopped: true,
              expected: .failed("boom")),
        .init(name: "a message too fresh for rush to have taken it",
              message: .init(id: "m", role: .human, text: "hi", at: now.addingTimeInterval(-2)),
              error: .init(text: "boom", at: now), expected: nil),
        .init(name: "a message older than a day",
              message: .init(id: "m", role: .human, text: "hi", at: now.addingTimeInterval(-2 * 86_400)),
              stopped: true, expected: nil),
        .init(name: "the agent's own message",
              message: .init(id: "m", role: .agent, text: "done", at: now.addingTimeInterval(-30)),
              error: .init(text: "boom", at: now), expected: nil),
        .init(name: "a session that is fine", expected: nil),
    ]

    @Test("a failure counts only for a human message the session took and could not answer", arguments: detectionCases)
    func detection(_ c: DetectionCase) {
        #expect(ConversationTurnNotice.failure(for: c.message, error: c.error, limit: c.limit, stopped: c.stopped, now: Self.now)
            == c.expected)
    }

    static let textCases: [(ConversationTurnNotice.Failure, String)] = [
        (.failed("Claude Code can't use your Claude subscription, usually because a payment is past due."),
         "Claude Code could not answer: Claude Code can't use your Claude subscription (payment past due). Your message was not answered."),
        (.failed("log in to continue: Failed to authenticate. API Error: 401 OAuth access token has expired. Re-authenticate to continue."),
         "Claude Code could not answer: its login expired, sign in again. Your message was not answered."),
        (.failed("not signed in"),
         "Claude Code could not answer: it is not signed in. Your message was not answered."),
        (.failed("API Error: 429 rate limit exceeded\nretry later"),
         "Claude Code could not answer: the model provider is rate limiting it (429 rate limit exceeded). Your message was not answered."),
        (.failed("API Error: 500 internal server error."),
         "Claude Code could not answer: 500 internal server error. Your message was not answered."),
        (.failed(String(repeating: "x", count: 400)),
         "Claude Code could not answer: \(String(repeating: "x", count: 239))…. Your message was not answered."),
        (.usageLimit(.init(window: "seven_day", resetsAt: ISO8601DateFormatter().date(from: "2027-01-16T07:00:00Z")!)),
         "Claude Code could not answer: weekly usage limit reached, resets Sat 08:00. Your message was not answered."),
        (.usageLimit(.init(window: "five_hour")),
         "Claude Code could not answer: 5-hour usage limit reached. Your message was not answered."),
        (.stopped,
         "Claude Code could not answer: its session stopped before it replied. Your message was not answered."),
    ]

    @Test("the notice says why in a few words, and when a usage limit resets", arguments: textCases)
    func text(_ failure: ConversationTurnNotice.Failure, _ expected: String) {
        // Wednesday 13 Jan 2027, 13:00 in Amsterdam.
        let now = ISO8601DateFormatter().date(from: "2027-01-13T12:00:00Z")!
        #expect(ConversationTurnNotice.text(failure, assistant: "Claude Code", now: now, timeZone: Self.amsterdam,
                                            locale: Self.britishEnglish) == expected)
    }

    @Test("rush's error decodes into the turn error, with its time, but not while a turn runs")
    func rushTurnError() throws {
        let json = #"""
        {"id":"ad22dd60","sessionId":"s","cwd":"/tmp","state":"idle","alive":false,"sleeping":true,
         "error":"log in to continue: Failed to authenticate.","updatedAt":"2026-12-19T07:06:59.784178+01:00",
         "turnBegan":"2026-12-19T07:06:35.686741+01:00"}
        """#
        let host = try JSONDecoder().decode(RushSessionInfo.self, from: Data(json.utf8))
        let error = try #require(host.turnError)
        #expect(error.text == "log in to continue: Failed to authenticate.")
        #expect(error.at.map { abs($0.timeIntervalSince(ISO8601DateFormatter().date(from: "2026-12-19T06:06:59Z")!)) < 1 } == true)

        let working = try JSONDecoder().decode(RushSessionInfo.self, from: Data(
            json.replacingOccurrences(of: #""state":"idle""#, with: #""state":"working""#).utf8))
        #expect(working.turnError == nil)
        let fine = try JSONDecoder().decode(RushSessionInfo.self, from: Data(
            json.replacingOccurrences(of: #""error":"log in to continue: Failed to authenticate.","#, with: #""error":"","#).utf8))
        #expect(fine.turnError == nil)
    }

    @Test("a notice is the agent's line in the log, marked: the conversation waits on the human but the agent has not replied")
    func noticeFolds() {
        let t0 = Self.now
        let data = [
            ConversationEvent.created("calm-heron", at: t0),
            .message("calm-heron", id: "msg_h", role: .human, text: "Continue", at: t0.addingTimeInterval(1)),
            .notice("calm-heron", id: ConversationTurnNotice.id(answering: "msg_h"), text: "Claude Code could not answer: boom.",
                    at: t0.addingTimeInterval(9)),
        ].reduce(into: Data()) { $0.append($1.line()) }
        let thread = ConversationLog.fold(data)[0]
        #expect(thread.messages.map(\.isNotice) == [false, true])
        #expect(thread.messages.last?.id == "notice-msg_h")
        #expect(thread.summary.waiting)
        #expect(thread.summary.unread)
        #expect(!thread.summary.replied)

        // Over the wire to the phone, the mark round-trips; a plain message has none.
        let wire = try! JSONEncoder.remote.encode(thread.detail)
        let back = try! JSONDecoder.remote.decode(RemoteConversationDetail.self, from: wire)
        #expect(back.messages.map(\.notice) == [nil, true])
    }
}

@Suite("Conversations: notice from the watcher")
@MainActor
struct ConversationTurnNoticeEngineTests {
    private func makeEngine() -> (MasterEngine, BoardStore, String) {
        let tmux = QuietTmux()
        let dir = NSTemporaryDirectory() + "kanban-notice-\(UUID().uuidString)"
        let store = BoardStore(
            effectHandler: EffectHandler(
                coordinationStore: CoordinationStore(basePath: dir),
                tmuxAdapter: tmux,
                queuedPromptJournal: QueuedPromptJournal(basePath: dir),
                humanMessageLog: HumanMessageLog(kanbanHome: dir),
                conversationStore: ConversationStore(kanbanHome: dir)
            ),
            discovery: ClaudeCodeSessionDiscovery(),
            coordinationStore: CoordinationStore(basePath: dir)
        )
        var platform = MasterPlatform()
        platform.kanbanHome = dir
        let engine = MasterEngine(
            store: store, settingsStore: SettingsStore(basePath: dir), launcher: LaunchSession(tmux: tmux),
            tmux: RoutingTmuxAdapter(rush: RushCliAdapter(executable: "/nonexistent/rush")),
            registry: CodingAssistantRegistry(), platform: platform)
        let link = Link(id: "card_a", name: "Card", projectPath: "/tmp/acme", column: .inProgress,
                        sessionLink: SessionLink(sessionId: "sid-a"), tmuxLink: TmuxLink(sessionName: "rush-ad22dd60"))
        store.dispatch(.createManualTask(link))
        store.dispatch(.tmuxLivenessScanned(live: ["rush-ad22dd60"]))
        return (engine, store, dir)
    }

    private func messages(_ engine: MasterEngine, _ conv: String) -> [RemoteConversationMessage] {
        engine.conversationStore.threads(cardId: "card_a").first { $0.summary.id == conv }?.messages ?? []
    }

    @Test("a turn that failed after the human's message gets one notice; an older error gets none")
    func failedTurn() async throws {
        let (engine, store, dir) = makeEngine()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let now = Date.now
        let conv = try await engine.createConversation(cardId: "card_a", RemoteConversationCreate(title: "Customer support"))
        try engine.appendConversation(cardId: "card_a", [
            .message(conv.id, id: "msg_h", role: .human, text: "Continue", at: now.addingTimeInterval(-30))
        ])

        store.dispatch(.rushErrorsScanned(["rush-ad22dd60": RushTurnError(text: "old failure", at: now.addingTimeInterval(-90))]))
        engine.noticeFailedConversationTurns(now: now)
        #expect(messages(engine, conv.id).map(\.id) == ["msg_h"])

        store.dispatch(.rushErrorsScanned(["rush-ad22dd60": RushTurnError(
            text: "Claude Code can't use your Claude subscription, usually because a payment is past due.",
            at: now.addingTimeInterval(-10))]))
        engine.noticeFailedConversationTurns(now: now)
        engine.noticeFailedConversationTurns(now: now.addingTimeInterval(1))
        let logged = messages(engine, conv.id)
        #expect(logged.map(\.id) == ["msg_h", "notice-msg_h"])
        #expect(logged.last?.isNotice == true)
        #expect(logged.last?.text == "Claude Code could not answer: Claude Code can't use your Claude subscription (payment past due). Your message was not answered.")
        #expect(store.state.conversations["card_a"]?.first?.waiting == true)
    }

    @Test("a session that ends after taking the message gets a notice; a message still queued does not")
    func stoppedSession() async throws {
        let (engine, store, dir) = makeEngine()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let now = Date.now
        let conv = try await engine.createConversation(cardId: "card_a", RemoteConversationCreate(title: "Deploy"))
        try engine.appendConversation(cardId: "card_a", [
            .message(conv.id, id: "msg_h", role: .human, text: "ship it", at: now.addingTimeInterval(-30))
        ])
        engine.noticeFailedConversationTurns(now: now)
        #expect(messages(engine, conv.id).count == 1)

        store.dispatch(.tmuxLivenessScanned(live: []))
        engine.noticeFailedConversationTurns(now: now.addingTimeInterval(2))
        #expect(messages(engine, conv.id).last?.text
            == "Claude Code could not answer: its session stopped before it replied. Your message was not answered.")

        // A queued message has not reached the session: no notice for it.
        let queued = QueuedPrompt(body: "and again", sendAutomatically: false, humanWrittenAt: now.addingTimeInterval(-30),
                                  conversation: conv.id)
        store.dispatch(.addQueuedPrompt(cardId: "card_a", prompt: queued, placement: .back))
        for _ in 0..<100 where messages(engine, conv.id).last?.id != queued.id { try? await Task.sleep(for: .milliseconds(20)) }
        engine.reloadConversations(cardId: "card_a")
        engine.noticeFailedConversationTurns(now: now.addingTimeInterval(4))
        #expect(messages(engine, conv.id).last?.id == queued.id)
    }
}
