import Testing
import Foundation
@testable import KanbanCodeCore

@Suite("LangWatchAttributeProvider")
struct LangWatchAttributeProviderTests {
    func makeHome() throws -> String {
        let dir = NSTemporaryDirectory() + "kanban-lw-provider-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("A machine without LangWatch gets no provider and no LangWatch folder")
    func noLangWatch() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(LangWatchAttributeProvider.install(home: home, environment: [:]) == false)
        #expect(!FileManager.default.fileExists(atPath: home + "/.langwatch"))
    }

    @Test("The provider is written once, executable, under ~/.langwatch")
    func writesOnce() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/.langwatch", withIntermediateDirectories: true)

        #expect(LangWatchAttributeProvider.install(home: home, environment: [:]))
        let path = home + "/.langwatch/attribute-providers/kanban"
        #expect(FileManager.default.isExecutableFile(atPath: path))
        #expect(try String(contentsOfFile: path, encoding: .utf8) == LangWatchAttributeProvider.script)
        #expect(LangWatchAttributeProvider.install(home: home, environment: [:]) == false)
    }

    @Test("The folder LangWatch is told to use wins")
    func followsOverride() {
        let path = LangWatchAttributeProvider.providerPath(
            home: "/nowhere",
            environment: [LangWatchAttributeProvider.directoryVariable: "/custom/providers"]
        )
        #expect(path == "/custom/providers/kanban")
    }

    @Test("The script is the same one the headless CLI installs")
    func matchesCli() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: repo.appendingPathComponent("cli/src/langwatch-attributes.ts"),
            encoding: .utf8
        )
        let start = try #require(source.range(of: "String.raw`"))
        let end = try #require(source.range(of: "`;", range: start.upperBound..<source.endIndex))
        #expect(String(source[start.upperBound..<end.lowerBound]) == LangWatchAttributeProvider.script)
    }
}
