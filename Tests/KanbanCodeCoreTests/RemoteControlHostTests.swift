import Foundation
import KanbanCodeRemoteKit
import Testing

@testable import KanbanCodeCore

private final class SentPrompts: TmuxManagerPort, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(session: String, text: String)] = []
    private var _escapes: [String] = []

    var sent: [(session: String, text: String)] { lock.withLock { _sent } }
    var escapes: [String] { lock.withLock { _escapes } }
    func escape(_ session: String) { lock.withLock { _escapes.append(session) } }
    private func record(_ session: String, _ text: String) { lock.withLock { _sent.append((session, text)) } }

    func listSessions() async throws -> [TmuxSession] { [] }
    func createSession(name: String, path: String, command: String?) async throws {}
    func killSession(name: String) async throws {}
    func findSessionForWorktree(sessions: [TmuxSession], worktreePath: String, branch: String?) -> TmuxSession? { nil }
    func sendPrompt(to sessionName: String, text: String) async throws { record(sessionName, text) }
    func pastePrompt(to sessionName: String, text: String) async throws { record(sessionName, text) }
    func pasteText(to sessionName: String, text: String) async throws {}
    func submitPrompt(to sessionName: String) async throws {}
    func capturePane(sessionName: String) async throws -> String { "" }
    func sendBracketedPaste(to sessionName: String) async throws {}
    func isAvailable() async -> Bool { true }
}

/// The app's remote control host over a real store: prompts, interrupts and
/// terminals go through the same actions and commands as the UI.
@Suite("Remote control host")
@MainActor
struct RemoteControlHostTests {
    private final class TmuxCommands: @unchecked Sendable {
        private let lock = NSLock()
        private var _runs: [(commands: [[String]], session: String)] = []
        var runs: [(commands: [[String]], session: String)] { lock.withLock { _runs } }
        func record(_ commands: [[String]], _ session: String) { lock.withLock { _runs.append((commands, session)) } }
    }

    private let tmuxCommands = TmuxCommands()

    /// A stand-in for the older `agtop` build of rush that logs each call
    /// and answers `info` with the queue in `queue.json`.
    private struct FakeRush {
        let dir = NSTemporaryDirectory() + "kanban-remote-rush-\(UUID().uuidString)"
        var path: String { "\(dir)/agtop" }

        init() throws {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let script = """
            #!/bin/sh
            echo "ARGS $*" >> '\(dir)/calls.log'
            case "$2" in
              send) echo "STDIN $(cat)" >> '\(dir)/calls.log' ;;
              queue) if [ -f '\(dir)/queue-error.txt' ]; then
                  cat '\(dir)/queue-error.txt' >&2
                  if [ -f '\(dir)/queue-after.json' ]; then cp '\(dir)/queue-after.json' '\(dir)/queue.json'; fi
                  exit 1
                fi ;;
              info) printf '{"id":"%s","sessionId":"s","cwd":"/r","state":"working","alive":true,"queue":%s}' "$3" "$(cat '\(dir)/queue.json' 2>/dev/null || echo '[]')" ;;
            esac
            """
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }

        func setQueue(_ queue: [String]) throws {
            try JSONEncoder().encode(queue).write(to: URL(fileURLWithPath: "\(dir)/queue.json"))
        }

        /// Makes `queue send` and `queue remove` fail with `message`,
        /// leaving the queue as `after` (nil: as it was).
        func failQueueCommands(_ message: String, after: [String]? = nil) throws {
            try message.write(toFile: "\(dir)/queue-error.txt", atomically: true, encoding: .utf8)
            if let after {
                try JSONEncoder().encode(after).write(to: URL(fileURLWithPath: "\(dir)/queue-after.json"))
            }
        }

        func calls() -> String { (try? String(contentsOfFile: "\(dir)/calls.log", encoding: .utf8)) ?? "" }
        func adapter() -> RushCliAdapter { RushCliAdapter(executable: path, scratchDirectory: "\(dir)/scratch") }
        func cleanup() { try? FileManager.default.removeItem(atPath: dir) }
    }

    private func makeHost(rush: RushCliAdapter = RushCliAdapter(executable: "/nonexistent/rush"),
                          configure: (MasterEngine) -> Void = { _ in }) -> (MasterRemoteControlHost, BoardStore, SentPrompts) {
        let tmux = SentPrompts()
        let dir = NSTemporaryDirectory() + "kanban-remote-host-\(UUID().uuidString)"
        let store = BoardStore(
            effectHandler: EffectHandler(
                coordinationStore: CoordinationStore(basePath: dir),
                tmuxAdapter: tmux,
                queuedPromptJournal: QueuedPromptJournal(basePath: dir)
            ),
            discovery: ClaudeCodeSessionDiscovery(),
            coordinationStore: CoordinationStore(basePath: dir)
        )
        let commands = tmuxCommands
        let engine = MasterEngine(
            store: store,
            settingsStore: SettingsStore(basePath: dir),
            launcher: LaunchSession(tmux: tmux),
            tmux: RoutingTmuxAdapter(rush: rush),
            registry: CodingAssistantRegistry()
        )
        configure(engine)
        let host = MasterRemoteControlHost(engine: engine, rush: rush, runTmux: { commands.record($0, $1) }) { session in tmux.escape(session) }
        return (host, store, tmux)
    }

    private func addCard(_ store: BoardStore, id: String, session: String, live: Bool, busy: Bool) {
        let link = Link(
            id: id, name: "Card \(id)", projectPath: "/tmp/acme", column: .inProgress,
            sessionLink: SessionLink(sessionId: "sid-\(id)"), tmuxLink: TmuxLink(sessionName: session)
        )
        store.dispatch(.createManualTask(link))
        store.dispatch(.tmuxLivenessScanned(live: live ? store.state.tmuxSessions.union([session]) : store.state.tmuxSessions))
        if busy { store.dispatch(.activityChanged(["sid-\(id)": .activelyWorking])) }
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<50 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test("an approval that needs the device's vault key is refused without what the key unlocked")
    func approvalNeedsTheDeviceKey() async throws {
        let (host, store, _) = makeHost()
        store.dispatch(.attentionRaised(AttentionRequest(
            id: "vault_sealed", cardId: nil, kind: .vaultApproval, title: "A card wants to use the Stripe key", body: "",
            options: AttentionRequest.vaultApprovalOptions, requiresBiometry: true,
            unseal: VaultUnsealChallenge(secrets: [.init(name: "STRIPE", sealed: "AAAA")]))))
        do {
            try await host.resolveAttention(id: "vault_sealed", resolution: "Approve once", by: "phone")
            Issue.record("an approval without the unlocked value must be refused")
        } catch let error as RemoteHostError {
            #expect(error.message == AttentionAnswerCopy.needsDeviceKey)
        }
        #expect(store.state.attentionRequests["vault_sealed"]?.isOpen == true)
        let unsealed = VaultUnsealed(values: ["STRIPE": "sk"], device: "abcd")
        try await host.resolveAttention(id: "vault_sealed", resolution: "Approve once", by: "phone", unsealed: unsealed)
        #expect(store.state.attentionRequests["vault_sealed"]?.resolution == "Approve once")

        // A denial needs no key.
        store.dispatch(.attentionRaised(AttentionRequest(
            id: "vault_sealed2", cardId: nil, kind: .vaultApproval, title: "A card wants to use the Stripe key", body: "",
            options: AttentionRequest.vaultApprovalOptions,
            unseal: VaultUnsealChallenge(secrets: [.init(name: "STRIPE", sealed: "AAAA")]))))
        try await host.resolveAttention(id: "vault_sealed2", resolution: "Deny", by: "phone")
        #expect(store.state.attentionRequests["vault_sealed2"]?.resolution == "Deny")
    }

    private final class Delivered: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [String: VaultUnsealed] = [:]
        private var _profiles: [String] = []
        var items: [String: VaultUnsealed] { lock.withLock { _items } }
        var profiles: [String] { lock.withLock { _profiles } }
        func add(_ id: String, _ unsealed: VaultUnsealed) { lock.withLock { _items[id] = unsealed } }
        func asked(_ profile: String) { lock.withLock { _profiles.append(profile) } }
    }

    private func ssoApproval(_ id: String, sealed: Bool = false) -> AttentionRequest {
        var challenge = VaultUnsealChallenge(awsSso: [.init(profile: "aws:lw-dev", role: .sso(profile: "lw-dev-sso"),
                                                            sessionName: "kanban-card_1")])
        if sealed { challenge.secrets = [.init(name: "STRIPE", sealed: "AAAA")] }
        return AttentionRequest(id: id, cardId: nil, kind: .vaultApproval, title: "A card wants AWS lw-dev access", body: "",
                                options: AttentionRequest.vaultApprovalOptions, requiresBiometry: true, unseal: challenge)
    }

    private nonisolated static let ssoCredentials = AwsProcessCredentials(AccessKeyId: "ASIASSO", SecretAccessKey: "x", SessionToken: "t",
                                                               Expiration: "2099-01-01T00:00:00Z")

    @Test("a phone approval of AWS SSO credentials is minted by the Mac's master, even from a phone that sends nothing")
    func ssoApprovalFromThePhone() async throws {
        let delivered = Delivered()
        let (host, store, _) = makeHost { engine in
            engine.vaultUnsealed = { id, unsealed in delivered.add(id, unsealed) }
            engine.ssoCredentials = { profile in delivered.asked(profile); return Self.ssoCredentials }
        }
        store.dispatch(.attentionRaised(ssoApproval("vault_sso")))
        // A phone build from before SSO profiles: Face ID, then no payload.
        try await host.resolveAttention(id: "vault_sso", resolution: "Approve once", by: "phone")
        #expect(store.state.attentionRequests["vault_sso"]?.resolution == "Approve once")
        #expect(delivered.items["vault_sso"]?.credentials["aws:lw-dev"]?.AccessKeyId == "ASIASSO")
        #expect(delivered.profiles == ["lw-dev-sso"])

        // Mixed: the phone unlocks the sealed part, the master mints the rest.
        store.dispatch(.attentionRaised(ssoApproval("vault_mixed", sealed: true)))
        do {
            try await host.resolveAttention(id: "vault_mixed", resolution: "Approve once", by: "phone")
            Issue.record("the sealed part still needs the device key")
        } catch let error as RemoteHostError {
            #expect(error.message == AttentionAnswerCopy.needsDeviceKey)
        }
        try await host.resolveAttention(id: "vault_mixed", resolution: "Approve once", by: "phone",
                                        unsealed: VaultUnsealed(values: ["STRIPE": "sk"], device: "abcd"))
        let mixed = try #require(delivered.items["vault_mixed"])
        #expect(mixed.values == ["STRIPE": "sk"] && mixed.device == "abcd")
        #expect(mixed.credentials["aws:lw-dev"]?.AccessKeyId == "ASIASSO")

        // What the Mac minted itself is not minted again.
        store.dispatch(.attentionRaised(ssoApproval("vault_mac")))
        try await host.resolveAttention(id: "vault_mac", resolution: "Approve once", by: "mac",
                                        unsealed: VaultUnsealed(credentials: ["aws:lw-dev": Self.ssoCredentials], device: "mac"))
        #expect(delivered.profiles == ["lw-dev-sso", "lw-dev-sso"])
    }

    @Test("a master without an AWS SSO sign-in refuses a phone approval of SSO credentials, and a refusal still goes through")
    func ssoApprovalWithoutASignIn() async throws {
        let (host, store, _) = makeHost()
        store.dispatch(.attentionRaised(ssoApproval("vault_sso")))
        do {
            try await host.resolveAttention(id: "vault_sso", resolution: "Approve once", by: "phone")
            Issue.record("a master without the sign-in cannot mint")
        } catch let error as RemoteHostError {
            #expect(error.message == AttentionAnswerCopy.ssoNeedsMac)
        }
        #expect(store.state.attentionRequests["vault_sso"]?.isOpen == true)
        try await host.resolveAttention(id: "vault_sso", resolution: "Deny", by: "phone")
        #expect(store.state.attentionRequests["vault_sso"]?.resolution == "Deny")
    }

    @Test("the Mac mints the SSO credentials of a request it shows for the server master that owns it")
    func ssoMintForAPeer() async throws {
        let (host, store, _) = makeHost { engine in
            engine.ssoCredentials = { _ in Self.ssoCredentials }
        }
        var mirrored = ssoApproval("vault_box")
        mirrored.machineId = "machine_box"
        store.dispatch(.attentionRaised(mirrored))
        let minted = try await host.mintAttentionSso(id: "vault_box")
        #expect(minted.credentials["aws:lw-dev"]?.AccessKeyId == "ASIASSO")
        // Nothing for a request that is not open here.
        try await host.resolveAttention(id: "vault_box", resolution: "Deny", by: "phone")
        await #expect(throws: RemoteHostError.self) { try await host.mintAttentionSso(id: "vault_box") }
        await #expect(throws: RemoteHostError.self) { try await host.mintAttentionSso(id: "vault_never") }
    }

    @Test("a failed SSO mint keeps the request open with what went wrong")
    func ssoMintFails() async throws {
        let (host, store, _) = makeHost { engine in
            engine.ssoCredentials = { profile in throw AwsSso.SsoError.expired(profile: profile, session: "langwatch-sso") }
        }
        store.dispatch(.attentionRaised(ssoApproval("vault_sso")))
        do {
            try await host.resolveAttention(id: "vault_sso", resolution: "Approve once", by: "phone")
            Issue.record("an expired sign-in mints nothing")
        } catch let error as RemoteHostError {
            #expect(error.message.contains("aws sso login --sso-session langwatch-sso"))
        }
        #expect(store.state.attentionRequests["vault_sso"]?.isOpen == true)
    }

    /// A device-code sign-in the test ends by hand; the SSO session stays
    /// expired until it ends signed in.
    private final class FakeDeviceLogin: @unchecked Sendable {
        private let lock = NSLock()
        private var _outcome: AwsSsoDeviceLogin.Outcome?
        private var _starts = 0
        private var _signedIn = false
        var starts: Int { lock.withLock { _starts } }
        var signedIn: Bool { lock.withLock { _signedIn } }
        let started = Date()

        func start(_ profile: String, _ session: String?) -> AwsSsoDeviceLogin {
            let code = lock.withLock { () -> String in
                _starts += 1
                _outcome = nil
                return "CODE-\(_starts)"
            }
            let prompt = AwsSsoSignIn(session: session ?? profile, verificationUri: "https://device.sso.example/",
                                      verificationUriComplete: "https://device.sso.example/?user_code=\(code)", userCode: code,
                                      startedAt: started, expiresAt: started.addingTimeInterval(600))
            return AwsSsoDeviceLogin(prompt: prompt, finished: { await self.wait() })
        }

        private func wait() async -> AwsSsoDeviceLogin.Outcome {
            while true {
                if let outcome = lock.withLock({ _outcome }) { return outcome }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        func end(_ outcome: AwsSsoDeviceLogin.Outcome) {
            lock.withLock {
                _outcome = outcome
                if outcome == .signedIn { _signedIn = true }
            }
        }
    }

    private func makeSignInHost(_ login: FakeDeviceLogin, _ delivered: Delivered) -> (MasterRemoteControlHost, BoardStore) {
        let (host, store, _) = makeHost { engine in
            engine.vaultUnsealed = { id, unsealed in delivered.add(id, unsealed) }
            engine.ssoCredentials = { profile in
                guard login.signedIn else { throw AwsSso.SsoError.expired(profile: profile, session: "langwatch-sso") }
                return Self.ssoCredentials
            }
            engine.ssoDeviceLogin = { profile, session in login.start(profile, session) }
        }
        return (host, store)
    }

    @Test("a phone approval that finds the SSO session expired waits on a device sign-in and goes through once it is done")
    func ssoApprovalWaitsOnTheDeviceSignIn() async throws {
        let login = FakeDeviceLogin()
        let delivered = Delivered()
        let (host, store) = makeSignInHost(login, delivered)
        store.dispatch(.attentionRaised(ssoApproval("vault_sso")))
        do {
            try await host.resolveAttention(id: "vault_sso", resolution: "Approve once", by: "phone")
            Issue.record("the answer waits on the sign-in")
        } catch let error as RemoteHostError {
            #expect(error.message == AttentionAnswerCopy.awaitingSsoSignIn)
        }
        let held = try #require(store.state.attentionRequests["vault_sso"])
        #expect(held.isOpen)
        #expect(held.ssoSignIn?.userCode == "CODE-1")
        #expect(held.ssoSignIn?.openURL == "https://device.sso.example/?user_code=CODE-1")
        #expect(held.ssoSignIn?.session == "langwatch-sso")
        #expect(store.state.openAttentionRequests.first { $0.id == "vault_sso" }?.ssoSignIn?.state == .waiting)
        #expect(delivered.items["vault_sso"] == nil)

        // The owner signs in on the phone: no second approval.
        login.end(.signedIn)
        await waitFor { store.state.attentionRequests["vault_sso"]?.isOpen == false }
        let sent = try #require(store.state.attentionRequests["vault_sso"])
        #expect(sent.resolution == "Approve once" && sent.resolvedBy == "phone")
        #expect(sent.ssoSignIn == nil)
        #expect(delivered.items["vault_sso"]?.credentials["aws:lw-dev"]?.AccessKeyId == "ASIASSO")
    }

    @Test("an expired device code shows as expired, and approving again starts a new one")
    func ssoDeviceCodeExpires() async throws {
        let login = FakeDeviceLogin()
        let delivered = Delivered()
        let (host, store) = makeSignInHost(login, delivered)
        store.dispatch(.attentionRaised(ssoApproval("vault_sso")))
        _ = try? await host.resolveAttention(id: "vault_sso", resolution: "Approve once", by: "phone")
        login.end(.expired)
        await waitFor { store.state.attentionRequests["vault_sso"]?.ssoSignIn?.state == .expired }
        #expect(store.state.attentionRequests["vault_sso"]?.ssoSignIn?.state == .expired)
        #expect(store.state.attentionRequests["vault_sso"]?.isOpen == true)

        do {
            try await host.resolveAttention(id: "vault_sso", resolution: "Approve once", by: "phone")
            Issue.record("the answer waits on the new sign-in")
        } catch let error as RemoteHostError {
            #expect(error.message == AttentionAnswerCopy.awaitingSsoSignIn)
        }
        #expect(login.starts == 2)
        #expect(store.state.attentionRequests["vault_sso"]?.ssoSignIn?.userCode == "CODE-2")
        #expect(store.state.attentionRequests["vault_sso"]?.ssoSignIn?.state == .waiting)
        login.end(.signedIn)
        await waitFor { store.state.attentionRequests["vault_sso"]?.isOpen == false }
        #expect(delivered.items["vault_sso"] != nil)
    }

    @Test("several approvals wait on one sign-in, and a refusal while it runs stays a refusal")
    func ssoSignInSharedAndRefused() async throws {
        let login = FakeDeviceLogin()
        let delivered = Delivered()
        let (host, store) = makeSignInHost(login, delivered)
        store.dispatch(.attentionRaised(ssoApproval("vault_a")))
        store.dispatch(.attentionRaised(ssoApproval("vault_b")))
        store.dispatch(.attentionRaised(ssoApproval("vault_c")))
        for id in ["vault_a", "vault_b", "vault_c"] {
            _ = try? await host.resolveAttention(id: id, resolution: "Approve once", by: "phone")
        }
        #expect(["vault_a", "vault_b", "vault_c"].allSatisfy { store.state.attentionRequests[$0]?.ssoSignIn != nil })
        try await host.resolveAttention(id: "vault_c", resolution: "Deny", by: "phone")
        login.end(.signedIn)
        await waitFor { store.state.attentionRequests["vault_a"]?.isOpen == false && store.state.attentionRequests["vault_b"]?.isOpen == false }
        #expect(store.state.attentionRequests["vault_a"]?.resolution == "Approve once")
        #expect(store.state.attentionRequests["vault_b"]?.resolution == "Approve once")
        #expect(store.state.attentionRequests["vault_c"]?.resolution == "Deny")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(delivered.items["vault_c"] == nil)
    }

    @Test("the Mac answers a server master's mint with the device sign-in while its session is expired")
    func ssoMintForAPeerWaitsOnTheSignIn() async throws {
        let login = FakeDeviceLogin()
        let (host, store) = makeSignInHost(login, Delivered())
        var mirrored = ssoApproval("vault_box")
        mirrored.machineId = "machine_box"
        store.dispatch(.attentionRaised(mirrored))
        let waiting = try await host.mintAttentionSso(id: "vault_box")
        #expect(waiting.credentials.isEmpty)
        #expect(waiting.signIn?.userCode == "CODE-1")
        login.end(.signedIn)
        let minted = try await host.mintAttentionSso(id: "vault_box")
        #expect(minted.credentials["aws:lw-dev"]?.AccessKeyId == "ASIASSO")
        #expect(minted.signIn == nil)
    }

    @Test("answering a request twice with the same answer is quiet, and no refusal names the request id")
    func answeringTwice() async throws {
        let (host, store, _) = makeHost()
        store.dispatch(.attentionRaised(AttentionRequest(
            id: "vault_abc123", cardId: nil, kind: .vaultApproval, title: "A card wants AWS lw-dev access", body: "",
            options: AttentionRequest.vaultApprovalOptions)))
        try await host.resolveAttention(id: "vault_abc123", resolution: "Approve once", by: "phone")
        #expect(store.state.openAttentionRequests.isEmpty)
        // The same answer again (a second tap, a retry) changes nothing.
        try await host.resolveAttention(id: "vault_abc123", resolution: "Approve once", by: "phone")
        #expect(store.state.attentionRequests["vault_abc123"]?.resolution == "Approve once")

        do {
            try await host.resolveAttention(id: "vault_abc123", resolution: "Deny", by: "mac")
            Issue.record("a different answer to a settled request must be refused")
        } catch let error as RemoteHostError {
            #expect(error.kind == .conflict)
            #expect(error.message == "This was already answered on the phone: Approve once.")
        }
        do {
            try await host.resolveAttention(id: "vault_never", resolution: "Deny", by: "mac")
            Issue.record("an unknown request must be refused")
        } catch let error as RemoteHostError {
            #expect(error.kind == .notFound)
            #expect(!error.message.contains("vault_never"))
        }
    }

    @Test("the board lists the store's cards")
    func board() async {
        let (host, store, _) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: false)
        let board = await host.board()
        let card = board.cards.first { $0.id == "card_a" }
        #expect(card?.isLive == true)
        #expect(card?.runtime == .tmux)
    }

    @Test("a prompt to an idle card goes out at once")
    func promptIdle() async throws {
        let (host, store, tmux) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: false)
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "hello", mode: .queue), images: [])
        await waitFor { !tmux.sent.isEmpty }
        #expect(tmux.sent.map(\.text) == ["hello"])
        #expect(store.state.links["card_a"]?.queuedPrompts == nil)
    }

    @Test("a queued prompt to a busy card waits in the card's queue")
    func promptBusy() async throws {
        let (host, store, tmux) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: true)
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "after this", mode: .queue), images: [])
        #expect(store.state.links["card_a"]?.queuedPrompts?.map(\.body) == ["after this"])
        #expect(store.state.links["card_a"]?.queuedPrompts?.first?.sendAutomatically == true)
        #expect(tmux.sent.isEmpty)
    }

    @Test("mode now interrupts a busy card, then sends")
    func promptNow() async throws {
        let (host, store, tmux) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: true)
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "stop, wrong file", mode: .now), images: [])
        await waitFor { !tmux.sent.isEmpty }
        #expect(tmux.escapes == ["card-a"])
        #expect(tmux.sent.map(\.text) == ["stop, wrong file"])
    }

    @Test("a card without a live session refuses prompts and interrupts with 409")
    func notLive() async {
        let (host, store, _) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: false, busy: false)
        await #expect(throws: RemoteHostError.conflict("card card_a has no live session; resume it first")) {
            try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "x"), images: [])
        }
        await #expect(throws: RemoteHostError.self) { try await host.interrupt(cardId: "card_a") }
        await #expect(throws: RemoteHostError.notFound("no card nope")) {
            try await host.interrupt(cardId: "nope")
        }
    }

    @Test("a prompt's images are written to files and queued with it")
    func promptImages() async throws {
        let (host, store, _) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: true)
        let jpeg = RemotePromptImages.Decoded(bytes: Data([0xFF, 0xD8, 0xFF, 0xE0]), fileExtension: "jpg")
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "this screen"), images: [jpeg])
        let paths = store.state.links["card_a"]?.queuedPrompts?.first?.imagePaths ?? []
        #expect(paths.count == 1)
        #expect(paths.first?.hasSuffix(".jpg") == true)
        #expect(paths.first.flatMap { FileManager.default.contents(atPath: $0) } == jpeg.bytes)
        paths.forEach { try? FileManager.default.removeItem(atPath: $0) }
    }

    @Test("send now on a queued prompt interrupts the turn and sends that prompt")
    func queuedSendNow() async throws {
        let (host, store, tmux) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: true)
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "first"), images: [])
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "second"), images: [])
        let second = try #require(store.state.links["card_a"]?.queuedPrompts?.last)
        #expect(await host.board().cards.first { $0.id == "card_a" }?.queuedPrompts.map(\.text) == ["first", "second"])

        try await host.sendQueuedPromptNow(cardId: "card_a", promptId: second.id)
        await waitFor { !tmux.sent.isEmpty }
        #expect(tmux.escapes == ["card-a"])
        #expect(tmux.sent.map(\.text) == ["second"])
        #expect(store.state.links["card_a"]?.queuedPrompts?.map(\.body) == ["first"])

        await #expect(throws: RemoteHostError.self) {
            try await host.sendQueuedPromptNow(cardId: "card_a", promptId: second.id)
        }
    }

    @Test("a queued prompt can be removed")
    func queuedRemove() async throws {
        let (host, store, tmux) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: true)
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "never mind"), images: [])
        let prompt = try #require(store.state.links["card_a"]?.queuedPrompts?.first)
        try await host.removeQueuedPrompt(cardId: "card_a", promptId: prompt.id)
        #expect(store.state.links["card_a"]?.queuedPrompts == nil)
        #expect(tmux.sent.isEmpty)
        await #expect(throws: RemoteHostError.self) {
            try await host.removeQueuedPrompt(cardId: "card_a", promptId: prompt.id)
        }
    }

    @Test("terminal scroll drives tmux copy-mode; rush is left to mouse reporting")
    func terminalScroll() async {
        let (host, _, _) = makeHost()
        await host.scrollTerminal(sessionName: "card-a", lines: 4)
        await host.scrollTerminal(sessionName: RushSessionName.name(rushId: "abcd1234"), lines: 4)
        #expect(tmuxCommands.runs.map(\.session) == ["card-a"])
        #expect(tmuxCommands.runs.first?.commands == RemoteTerminalScroll.tmuxCommands(session: "card-a", lines: 4))
    }

    @Test("a rush card sends through rush: queue lets rush queue it, now goes mid-turn, never Esc")
    func rushPrompts() async throws {
        let fake = try FakeRush()
        defer { fake.cleanup() }
        let (host, store, tmux) = makeHost(rush: fake.adapter())
        addCard(store, id: "card_a", session: "rush-0a1b2c3d", live: true, busy: true)
        try fake.setQueue(["after this"])
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "after this", mode: .queue), images: [])
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "right now", mode: .now), images: [])
        let calls = fake.calls()
        #expect(calls.contains("ARGS session send 0a1b2c3d\nSTDIN after this"))
        #expect(calls.contains("ARGS session send 0a1b2c3d --now\nSTDIN right now"))
        #expect(tmux.escapes.isEmpty)
        #expect(tmux.sent.isEmpty)
        #expect(store.state.links["card_a"]?.queuedPrompts == nil)
        // The queue rush reports is the card's queue.
        #expect(store.state.rushQueues == ["rush-0a1b2c3d": ["after this"]])
        let card = await host.board().cards.first { $0.id == "card_a" }
        #expect(card?.queuedPrompts.map(\.text) == ["after this"])
        #expect(card?.queuedPromptCount == 1)
    }

    @Test("a rush card gets the text with its [Image #N] markers and the images as files")
    func rushImageMarkers() async throws {
        let fake = try FakeRush()
        defer { fake.cleanup() }
        let (host, store, _) = makeHost(rush: fake.adapter())
        addCard(store, id: "card_a", session: "rush-0a1b2c3d", live: true, busy: false)
        let jpeg = RemotePromptImages.Decoded(bytes: Data([0xFF, 0xD8, 0xFF, 0xE0]), fileExtension: "jpg")
        try await host.sendPrompt(cardId: "card_a", RemotePromptRequest(text: "what is [Image #1] showing"), images: [jpeg])
        let calls = fake.calls()
        #expect(calls.contains("STDIN what is [Image #1] showing"))
        #expect(calls.contains("--image "))
        #expect(!calls.contains("![]("))
    }

    @Test("send now and remove on a rush queued message map to rush's queue commands")
    func rushQueueActions() async throws {
        let fake = try FakeRush()
        defer { fake.cleanup() }
        let (host, store, _) = makeHost(rush: fake.adapter())
        addCard(store, id: "card_a", session: "rush-0a1b2c3d", live: true, busy: true)
        store.dispatch(.rushQueueRead(sessionName: "rush-0a1b2c3d", queue: ["one", "two"]))
        try fake.setQueue(["one", "two"])
        let ids = await host.board().cards.first { $0.id == "card_a" }?.queuedPrompts.map(\.id) ?? []
        #expect(ids.count == 2)

        try await host.sendQueuedPromptNow(cardId: "card_a", promptId: ids[1])
        #expect(fake.calls().contains("ARGS session queue 0a1b2c3d send 1 --was two"))
        try fake.setQueue(["one"])
        try await host.removeQueuedPrompt(cardId: "card_a", promptId: ids[0])
        #expect(fake.calls().contains("ARGS session queue 0a1b2c3d remove 0 --was one"))

        // rush sent it when the turn ended: send now has nothing left to do.
        try fake.setQueue([])
        try await host.sendQueuedPromptNow(cardId: "card_a", promptId: ids[1])
        #expect(store.state.rushQueues.isEmpty)
        await #expect(throws: RemoteHostError.notFound("card card_a has no queued prompt \(ids[1]); it may have been sent already")) {
            try await host.removeQueuedPrompt(cardId: "card_a", promptId: ids[1])
        }
    }

    @Test("send now on a message rush sent while the board still showed it is taken as sent, not reposted")
    func rushQueueSendRace() async throws {
        let fake = try FakeRush()
        defer { fake.cleanup() }
        let (host, store, _) = makeHost(rush: fake.adapter())
        addCard(store, id: "card_a", session: "rush-0a1b2c3d", live: true, busy: true)
        let long = "ok I have several things to comment on:\n\n" + String(repeating: "[Image #1] a long note ", count: 600)
        store.dispatch(.rushQueueRead(sessionName: "rush-0a1b2c3d", queue: [long]))
        try fake.setQueue([long])
        let id = try #require(await host.board().cards.first { $0.id == "card_a" }?.queuedPrompts.first?.id)
        // The CLI reads the queue first and finds the message gone.
        try fake.failQueueCommands("no such message in the queue", after: [])

        try await host.sendQueuedPromptNow(cardId: "card_a", promptId: id)

        #expect(fake.calls().contains("ARGS session queue 0a1b2c3d send 0 --was ok I have"))
        #expect(!fake.calls().contains("ARGS session send"))
        #expect(store.state.rushQueues.isEmpty)
        #expect(await host.board().cards.first { $0.id == "card_a" }?.queuedPrompts.isEmpty == true)
    }

    @Test("a rush queue command that times out after the message went out is taken as sent")
    func rushQueueSendTimedOutButSent() async throws {
        let fake = try FakeRush()
        defer { fake.cleanup() }
        let (host, store, _) = makeHost(rush: fake.adapter())
        addCard(store, id: "card_a", session: "rush-0a1b2c3d", live: true, busy: true)
        store.dispatch(.rushQueueRead(sessionName: "rush-0a1b2c3d", queue: ["one", "two"]))
        try fake.setQueue(["one", "two"])
        let ids = await host.board().cards.first { $0.id == "card_a" }?.queuedPrompts.map(\.id) ?? []
        try fake.failQueueCommands("session 0a1b2c3d didn't answer", after: ["one"])

        try await host.sendQueuedPromptNow(cardId: "card_a", promptId: ids[1])

        #expect(store.state.rushQueues == ["rush-0a1b2c3d": ["one"]])
    }

    @Test("a rush queue send refused while the message is still queued fails and keeps it queued")
    func rushQueueSendRealFailure() async throws {
        let fake = try FakeRush()
        defer { fake.cleanup() }
        let (host, store, _) = makeHost(rush: fake.adapter())
        addCard(store, id: "card_a", session: "rush-0a1b2c3d", live: true, busy: true)
        store.dispatch(.rushQueueRead(sessionName: "rush-0a1b2c3d", queue: ["one"]))
        try fake.setQueue(["one"])
        let id = try #require(await host.board().cards.first { $0.id == "card_a" }?.queuedPrompts.first?.id)
        try fake.failQueueCommands("session 0a1b2c3d went away")

        await #expect(throws: RemoteHostError.conflict("rush: session 0a1b2c3d went away")) {
            try await host.sendQueuedPromptNow(cardId: "card_a", promptId: id)
        }
        #expect(store.state.rushQueues == ["rush-0a1b2c3d": ["one"]])
    }

    @Test("removing a message rush already sent says it was sent")
    func rushQueueRemoveAfterSend() async throws {
        let fake = try FakeRush()
        defer { fake.cleanup() }
        let (host, store, _) = makeHost(rush: fake.adapter())
        addCard(store, id: "card_a", session: "rush-0a1b2c3d", live: true, busy: true)
        store.dispatch(.rushQueueRead(sessionName: "rush-0a1b2c3d", queue: ["one"]))
        try fake.setQueue(["one"])
        let id = try #require(await host.board().cards.first { $0.id == "card_a" }?.queuedPrompts.first?.id)
        try fake.failQueueCommands("that message has already been sent", after: [])

        await #expect(throws: RemoteHostError.notFound("card card_a has no queued prompt \(id); it was sent already")) {
            try await host.removeQueuedPrompt(cardId: "card_a", promptId: id)
        }
        #expect(store.state.rushQueues.isEmpty)
    }

    @Test("interrupt sends Esc to the live session")
    func interrupt() async throws {
        let (host, store, tmux) = makeHost()
        addCard(store, id: "card_a", session: "card-a", live: true, busy: true)
        try await host.interrupt(cardId: "card_a")
        #expect(tmux.escapes == ["card-a"])
    }

    @Test("terminals: rush opens its own UI, tmux attaches, unknown sessions are refused")
    func terminals() async throws {
        let (host, store, _) = makeHost()
        addCard(store, id: "card_a", session: "rush-0123abcd", live: true, busy: false)
        addCard(store, id: "card_b", session: "card-b", live: true, busy: false)
        let rush = try await host.terminalCommand(cardId: "card_a", sessionName: "rush-0123abcd")
        #expect(rush == RushCliAdapter.openCommand(id: "0123abcd"))
        #expect(rush.contains("open") && rush.contains("0123abcd"))
        let tmux = try await host.terminalCommand(cardId: "card_b", sessionName: "card-b")
        #expect(Array(tmux.suffix(3)) == ["attach-session", "-t", "card-b"])
        await #expect(throws: RemoteHostError.self) {
            _ = try await host.terminalCommand(cardId: "card_b", sessionName: "card-a")
        }
    }

    @Test("board changes yield when the store's cards change")
    func changes() async throws {
        let (host, store, _) = makeHost()
        let stream = host.boardChanges()
        try await Task.sleep(for: .milliseconds(50))
        let got = Task { () -> Bool in
            for await _ in stream { return true }
            return false
        }
        addCard(store, id: "card_a", session: "card-a", live: true, busy: false)
        let result = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { await got.value }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                return false
            }
            let first = try await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(result)
    }
}
