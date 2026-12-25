import Testing
import Foundation
@testable import KanbanCodeCore

@Suite("GhCliAdapter")
struct GhCliAdapterTests {

    // MARK: - parseRepoSlug

    @Test("ssh scp-style remote")
    func sshScpStyle() {
        let slug = GhCliAdapter.parseRepoSlug("git@github.com:langwatch/langwatch.git")
        #expect(slug?.owner == "langwatch")
        #expect(slug?.name == "langwatch")
        #expect(slug?.host == "github.com")
    }

    @Test("https remote with .git suffix")
    func httpsWithGitSuffix() {
        let slug = GhCliAdapter.parseRepoSlug("https://github.com/langwatch/langwatch.git")
        #expect(slug?.owner == "langwatch")
        #expect(slug?.name == "langwatch")
        #expect(slug?.host == "github.com")
    }

    @Test("https remote without .git suffix")
    func httpsBare() {
        let slug = GhCliAdapter.parseRepoSlug("https://github.com/rogeriochaves/skills")
        #expect(slug?.owner == "rogeriochaves")
        #expect(slug?.name == "skills")
        #expect(slug?.host == "github.com")
    }

    @Test("ssh url-style remote")
    func sshUrlStyle() {
        let slug = GhCliAdapter.parseRepoSlug("ssh://git@github.com/langwatch/langwatch.git")
        #expect(slug?.owner == "langwatch")
        #expect(slug?.name == "langwatch")
        #expect(slug?.host == "github.com")
    }

    @Test("enterprise host is kept in the slug so different hosts never group together")
    func enterpriseHost() {
        let slug = GhCliAdapter.parseRepoSlug("git@github.acme-internal.com:platform/api.git")
        #expect(slug?.owner == "platform")
        #expect(slug?.name == "api")
        #expect(slug?.host == "github.acme-internal.com")
    }

    @Test("trailing newline from git remote get-url is tolerated")
    func trailingNewline() {
        let slug = GhCliAdapter.parseRepoSlug("git@github.com:langwatch/langwatch.git\n")
        #expect(slug?.owner == "langwatch")
        #expect(slug?.name == "langwatch")
    }

    @Test("non-remote strings do not parse")
    func garbage() {
        #expect(GhCliAdapter.parseRepoSlug("/Users/someone/Projects/langwatch") == nil)
        #expect(GhCliAdapter.parseRepoSlug("") == nil)
        #expect(GhCliAdapter.parseRepoSlug("https://github.com/onlyowner") == nil)
    }

    // MARK: - resolveRepoSlug

    @Test("a folder with no GitHub repository is asked about once every ten minutes, a missing one never")
    func unresolvedFoldersAreRemembered() async throws {
        let dir = NSTemporaryDirectory() + "kanban-gh-slug-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/folder", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let gh = dir + "/gh"
        try "#!/bin/sh\necho call >> '\(dir)/calls'\nexit 1\n".write(toFile: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
        func calls() -> Int {
            ((try? String(contentsOfFile: dir + "/calls", encoding: .utf8)) ?? "").split(separator: "\n").count
        }

        let adapter = GhCliAdapter(ghPath: gh)
        let now = Date()
        #expect(await adapter.resolveRepoSlug(repoRoot: dir + "/gone", now: now) == nil)
        #expect(await adapter.resolveRepoSlug(repoRoot: "~/kanban-no-such-folder-\(UUID().uuidString)", now: now) == nil)
        #expect(calls() == 0)
        #expect(await adapter.resolveRepoSlug(repoRoot: dir + "/folder", now: now) == nil)
        #expect(await adapter.resolveRepoSlug(repoRoot: dir + "/folder", now: now.addingTimeInterval(60)) == nil)
        #expect(calls() == 1)
        #expect(await adapter.resolveRepoSlug(repoRoot: dir + "/folder", now: now.addingTimeInterval(601)) == nil)
        #expect(calls() == 2)
    }
}
