import Foundation

/// Managed blocks of a mirrored text file that belong to one machine, such
/// as a tool's command with that machine's absolute paths. A block runs from
/// a line holding `>>> <name> begin >>>` to the next line holding
/// `<<< <name> end <<<`, in any comment style (`#`, `<!-- -->`). A begin line
/// with no end line is not a block.
public enum SyncLocalBlocks {
    struct Block {
        /// Lines before the block once every named block is taken out.
        var index: Int
        var lines: [Substring]
    }

    /// `data` without the named blocks. Content that is not UTF-8 text, or
    /// holds none of the blocks, comes back as it was.
    public static func strip(_ data: Data, names: [String]) -> Data {
        guard let split = split(data, names: names) else { return data }
        return Data(split.rest.joined(separator: "\n").utf8)
    }

    /// `incoming` (a peer's version, with its blocks taken out) with the
    /// named blocks of `current` (this machine's file) put back where they
    /// were: a block keeps the number of lines above it, or goes last when
    /// the incoming file is shorter. Without `current`, or a block in it,
    /// the incoming bytes stand.
    public static func restore(into incoming: Data, from current: Data?, names: [String]) -> Data {
        guard let current, let local = split(current, names: names), !local.blocks.isEmpty else {
            return strip(incoming, names: names)
        }
        guard let text = String(data: incoming, encoding: .utf8) else { return incoming }
        var lines = split(incoming, names: names)?.rest ?? text.split(separator: "\n", omittingEmptySubsequences: false)
        let endsWithNewline = lines.count > 1 && lines.last == ""
        var shift = 0
        for block in local.blocks {
            let limit = lines.count - (endsWithNewline ? 1 : 0)
            let at = min(block.index + shift, limit)
            lines.insert(contentsOf: block.lines, at: at)
            shift += block.lines.count
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// The lines outside the named blocks, and each block with where it sat.
    /// Nil when there is nothing to take out.
    static func split(_ data: Data, names: [String]) -> (rest: [Substring], blocks: [Block])? {
        guard !names.isEmpty, data.range(of: Data(">>>".utf8)) != nil,
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var rest: [Substring] = []
        var blocks: [Block] = []
        var i = 0
        while i < lines.count {
            if let name = names.first(where: { lines[i].contains(">>> \($0) begin >>>") }),
               let end = lines[(i + 1)...].firstIndex(where: { $0.contains("<<< \(name) end <<<") }) {
                blocks.append(Block(index: rest.count, lines: Array(lines[i...end])))
                i = end + 1
                continue
            }
            rest.append(lines[i])
            i += 1
        }
        return blocks.isEmpty ? nil : (rest, blocks)
    }
}
