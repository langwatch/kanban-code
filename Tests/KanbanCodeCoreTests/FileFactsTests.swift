import Testing
import Foundation
@testable import KanbanCodeCore

@Suite("FileFacts")
struct FileFactsTests {
    @Test("says the same as FileManager for a file, a folder and a link, and nothing for a missing path")
    func sameAsFileManager() throws {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "kanban-file-facts-\(UUID().uuidString)"
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        let file = dir + "/file", link = dir + "/link"
        try "twelve bytes".write(toFile: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file)
        try fm.createSymbolicLink(atPath: link, withDestinationPath: file)

        for (path, kind) in [(file, FileFacts.Kind.file), (dir, .directory), (link, .symlink)] {
            let facts = try #require(FileFacts(path))
            let attributes = try fm.attributesOfItem(atPath: path)
            #expect(facts.kind == kind)
            #expect(facts.size == attributes[.size] as? Int)
            #expect(facts.mode == attributes[.posixPermissions] as? Int)
            #expect(facts.inode == (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
            let modified = try #require(attributes[.modificationDate] as? Date)
            #expect(abs(facts.modified.timeIntervalSince(modified)) < 0.000_01)
        }
        #expect(FileFacts(file)?.size == 12)
        #expect(FileFacts(dir + "/gone") == nil)
    }
}
