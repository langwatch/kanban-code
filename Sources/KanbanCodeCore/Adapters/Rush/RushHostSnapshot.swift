import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The rush hosts of this machine, kept between the callers that ask for
/// them: the reconcile loop, the token monitor and the vault.
///
/// `rush session list` starts a process and reads every session ever
/// started, hundreds of them, though only the few that run a turn change.
/// rush keeps each session in `sessions/<id>/info.json`, so a look at the
/// file times tells which ones did. Those are read from their file; the list
/// is asked for again when a host started, stopped, slept or woke, and at
/// least once every `maxAge`, which bounds how long anything the files do
/// not say can stay unseen.
actor RushHostSnapshot {
    struct FileStamp: Equatable, Sendable {
        var modifiedSeconds: Int
        var modifiedNanoseconds: Int
        var size: Int
        var inode: UInt64
    }

    private struct Listed {
        var hosts: [RushSessionInfo]
        var stamps: [String: FileStamp]
        var at: ContinuousClock.Instant
    }

    private let directory: String
    private let maxAge: Duration
    private var listed: Listed?
    private var listing: Task<Listed, Error>?

    init(directory: String, maxAge: Duration = .seconds(60)) {
        self.directory = directory
        self.maxAge = maxAge
    }

    /// The one snapshot of `directory` in this process.
    static func shared(directory: String) -> RushHostSnapshot {
        sharedLock.withLock {
            if let known = sharedSnapshots[directory] { return known }
            let made = RushHostSnapshot(directory: directory)
            sharedSnapshots[directory] = made
            return made
        }
    }

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedSnapshots: [String: RushHostSnapshot] = [:]

    /// Where rush keeps its sessions: under `RUSH_HOME`, else its folder,
    /// else the one it had as agtop while that is the one in use.
    static func defaultDirectory(home: String = NSHomeDirectory(),
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let set = environment["RUSH_HOME"], !set.isEmpty { return set + "/sessions" }
        let files = FileManager.default
        let isAgtop = !files.fileExists(atPath: home + "/.config/rush/config.json")
            && files.fileExists(atPath: home + "/.config/agtop/config.json")
        return home + (isAgtop ? "/.config/agtop/sessions" : "/.config/rush/sessions")
    }

    /// Every host, as `list` (`rush session list`) gives them now. A
    /// caller that arrives while the list runs waits for it, then checks the
    /// files again: the list may have started before what the caller did.
    func hosts(list: @escaping @Sendable () async throws -> [RushSessionInfo]) async throws -> [RushSessionInfo] {
        while let running = listing { _ = await running.result }
        let stamps = Self.stamps(in: directory)
        if let current = listed, current.at.duration(to: .now) < maxAge,
           let hosts = Self.refreshed(current.hosts, from: current.stamps, to: stamps, directory: directory) {
            listed = Listed(hosts: hosts, stamps: stamps, at: current.at)
            return hosts
        }
        let task = Task { Listed(hosts: try await list(), stamps: stamps, at: .now) }
        listing = task
        defer { listing = nil }
        let fresh = try await task.value
        // A list the files do not match is not this folder's: asked each time.
        listed = Self.matches(fresh.hosts, directory: directory) ? fresh : nil
        return fresh.hosts
    }

    /// `hosts` with the changed ones read from their files, or nil when the
    /// change is one only rush can tell: a host that is new, gone, asleep,
    /// awake again or run by another process.
    static func refreshed(_ hosts: [RushSessionInfo], from old: [String: FileStamp], to new: [String: FileStamp],
                          directory: String) -> [RushSessionInfo]? {
        guard old.count == new.count else { return nil }
        var changed = Set<String>()
        for (id, stamp) in new {
            guard let before = old[id] else { return nil }
            if before != stamp { changed.insert(id) }
        }
        var hosts = hosts
        for index in hosts.indices {
            let known = hosts[index]
            if known.alive {
                guard let pid = known.hostPid, isRunning(pid) else { return nil }
            }
            guard changed.remove(known.id) != nil else { continue }
            guard known.alive, var info = read(id: known.id, directory: directory),
                  info.id == known.id, info.hostPid == known.hostPid, info.sessionId == known.sessionId,
                  !info.sleeping, info.state != "stopped" else { return nil }
            info.alive = true
            info.kind = info.kind ?? known.kind
            hosts[index] = info
        }
        return changed.isEmpty ? hosts : nil
    }

    /// Whether the files in `directory` are the ones the list was made of:
    /// the running hosts have their process in them.
    private static func matches(_ hosts: [RushSessionInfo], directory: String) -> Bool {
        let running = hosts.filter(\.alive)
        return !running.isEmpty && running.allSatisfy { host in
            host.hostPid != nil && read(id: host.id, directory: directory)?.hostPid == host.hostPid
        }
    }

    private static func read(id: String, directory: String) -> RushSessionInfo? {
        guard let data = FileManager.default.contents(atPath: "\(directory)/\(id)/info.json") else { return nil }
        return try? JSONDecoder().decode(RushSessionInfo.self, from: data)
    }

    private static func isRunning(_ pid: Int) -> Bool {
        kill(pid_t(pid), 0) == 0 || errno == EPERM
    }

    static func stamps(in directory: String) -> [String: FileStamp] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        var out: [String: FileStamp] = [:]
        out.reserveCapacity(ids.count)
        for id in ids {
            var info = stat()
            guard stat("\(directory)/\(id)/info.json", &info) == 0 else { continue }
            #if canImport(Darwin)
            let modified = info.st_mtimespec
            #else
            let modified = info.st_mtim
            #endif
            out[id] = FileStamp(modifiedSeconds: Int(modified.tv_sec), modifiedNanoseconds: Int(modified.tv_nsec),
                                size: Int(info.st_size), inode: UInt64(info.st_ino))
        }
        return out
    }
}
