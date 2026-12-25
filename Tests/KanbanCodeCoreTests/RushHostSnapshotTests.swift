import Testing
import Foundation
@testable import KanbanCodeCore

@Suite("rush hosts between two lists")
struct RushHostSnapshotTests {
    /// A rush sessions folder, and a list made of it that counts its calls.
    final class Folder: @unchecked Sendable {
        let path = NSTemporaryDirectory() + "kanban-rush-sessions-\(UUID().uuidString)"
        private let lock = NSLock()
        private var count = 0
        var delay: Duration = .zero
        var calls: Int { lock.withLock { count } }
        let pid = Int(ProcessInfo.processInfo.processIdentifier)

        func put(_ id: String, state: String, pid: Int? = nil, extra: String = "") throws {
            let dir = "\(path)/\(id)"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let json = #"{"id":"\#(id)","sessionId":"s-\#(id)","cwd":"/repo","state":"\#(state)","hostPid":\#(pid ?? self.pid)\#(extra)}"#
            try json.write(toFile: "\(dir)/info.json", atomically: true, encoding: .utf8)
        }

        func list() async throws -> [RushSessionInfo] {
            lock.withLock { count += 1 }
            let hosts = try FileManager.default.contentsOfDirectory(atPath: path).sorted().map { id in
                var info = try JSONDecoder().decode(RushSessionInfo.self, from: Data(contentsOf: URL(fileURLWithPath: "\(path)/\(id)/info.json")))
                info.alive = !info.sleeping && info.state != "stopped"
                return info
            }
            if delay > .zero { try await Task.sleep(for: delay) }
            return hosts
        }

        func remove() { try? FileManager.default.removeItem(atPath: path) }
    }

    @Test("rush is not asked again while nothing changed, and a turn is read from its file")
    func turnsComeFromFiles() async throws {
        let folder = Folder()
        defer { folder.remove() }
        try folder.put("aaaaaaaa", state: "idle")
        try folder.put("bbbbbbbb", state: "stopped")
        let snapshot = RushHostSnapshot(directory: folder.path)
        _ = try await snapshot.hosts { try await folder.list() }
        _ = try await snapshot.hosts { try await folder.list() }
        #expect(folder.calls == 1)

        try folder.put("aaaaaaaa", state: "blocked", extra: #","needs":"asks: which one?","queue":["next"]"#)
        let hosts = try await snapshot.hosts { try await folder.list() }
        #expect(folder.calls == 1)
        #expect(hosts.first?.blockedOn == "asks: which one?")
        #expect(hosts.first?.queue == ["next"])
        #expect(hosts.count == 2)
    }

    @Test("a host that is new, slept, woke or stopped has rush asked again")
    func transitionsAsk() async throws {
        let folder = Folder()
        defer { folder.remove() }
        try folder.put("aaaaaaaa", state: "idle")
        try folder.put("cccccccc", state: "working")
        let snapshot = RushHostSnapshot(directory: folder.path)
        _ = try await snapshot.hosts { try await folder.list() }

        try folder.put("bbbbbbbb", state: "working")
        #expect(try await snapshot.hosts { try await folder.list() }.count == 3)
        #expect(folder.calls == 2)

        try folder.put("aaaaaaaa", state: "idle", extra: #","sleeping":true"#)
        #expect(try await snapshot.hosts { try await folder.list() }.first?.alive == false)
        #expect(folder.calls == 3)

        try folder.put("aaaaaaaa", state: "working")
        #expect(try await snapshot.hosts { try await folder.list() }.first?.alive == true)
        #expect(folder.calls == 4)

        try folder.put("bbbbbbbb", state: "stopped")
        #expect(try await snapshot.hosts { try await folder.list() }[1].isOpen == false)
        #expect(folder.calls == 5)
    }

    @Test("a host whose process is gone has rush asked again")
    func deadProcess() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        try folder.put("aaaaaaaa", state: "working", pid: Int(process.processIdentifier))
        let snapshot = RushHostSnapshot(directory: folder.path)
        _ = try await snapshot.hosts { try await folder.list() }
        process.terminate()
        process.waitUntilExit()
        _ = try await snapshot.hosts { try await folder.list() }
        #expect(folder.calls == 2)
    }

    @Test("callers at the same time share one list, and an old one is asked for again")
    func sharedAndBounded() async throws {
        let folder = Folder()
        defer { folder.remove() }
        folder.delay = .milliseconds(100)
        try folder.put("aaaaaaaa", state: "idle")
        let snapshot = RushHostSnapshot(directory: folder.path)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 { group.addTask { try await snapshot.hosts { try await folder.list() }.count } }
            for try await count in group { #expect(count == 1) }
        }
        #expect(folder.calls == 1)

        let brief = RushHostSnapshot(directory: folder.path, maxAge: .zero)
        _ = try await brief.hosts { try await folder.list() }
        _ = try await brief.hosts { try await folder.list() }
        #expect(folder.calls == 3)
    }

    @Test("a list from another folder is never kept")
    func foreignList() async throws {
        let folder = Folder(), empty = Folder()
        defer { folder.remove() }
        try folder.put("aaaaaaaa", state: "idle")
        let snapshot = RushHostSnapshot(directory: empty.path)
        _ = try await snapshot.hosts { try await folder.list() }
        _ = try await snapshot.hosts { try await folder.list() }
        #expect(folder.calls == 2)
    }

    @Test("the folder follows RUSH_HOME, else rush's, else agtop's while only that one is set up")
    func directory() throws {
        let home = NSTemporaryDirectory() + "kanban-rush-home-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(RushHostSnapshot.defaultDirectory(home: home, environment: ["RUSH_HOME": "/r"]) == "/r/sessions")
        #expect(RushHostSnapshot.defaultDirectory(home: home, environment: [:]) == home + "/.config/rush/sessions")
        try FileManager.default.createDirectory(atPath: home + "/.config/agtop", withIntermediateDirectories: true)
        try "{}".write(toFile: home + "/.config/agtop/config.json", atomically: true, encoding: .utf8)
        #expect(RushHostSnapshot.defaultDirectory(home: home, environment: [:]) == home + "/.config/agtop/sessions")
    }
}
