import Foundation

/// The `kanban` attribute provider for the LangWatch Claude Code plugin.
///
/// On every prompt the plugin runs the executables in
/// `~/.langwatch/attribute-providers/` with the hook payload on stdin and
/// stamps the attributes they print on that turn's calls in LangWatch. This
/// one names the Kanban conversation the prompt came from (the
/// `[conversation <slug> "<title>"]` header Kanban puts in front of it) and
/// the card the session runs on, so a session's cost splits by conversation.
public enum LangWatchAttributeProvider {
    /// Overrides the providers folder, as the LangWatch plugin reads it.
    public static let directoryVariable = "LANGWATCH_ATTRIBUTE_PROVIDERS_DIR"

    /// Where the provider goes: nil when LangWatch is not set up on this
    /// machine, so a machine without it gets no LangWatch folder.
    public static func providerPath(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let dir = environment[directoryVariable], !dir.isEmpty {
            return (dir as NSString).appendingPathComponent("kanban")
        }
        let langwatch = (home as NSString).appendingPathComponent(".langwatch")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: langwatch, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        return (langwatch as NSString).appendingPathComponent("attribute-providers/kanban")
    }

    /// Write the provider when it is missing or a release changed it.
    /// Returns true when the file was written.
    @discardableResult
    public static func install(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let path = providerPath(home: home, environment: environment) else { return false }
        if (try? String(contentsOfFile: path, encoding: .utf8)) == script { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return true
        } catch {
            return false
        }
    }

    /// The provider. Node is there wherever the LangWatch CLI runs it.
    /// Kept the same as `KANBAN_ATTRIBUTE_PROVIDER` in cli/src/hooks.ts.
    public static let script = #"""
    #!/usr/bin/env node
    // Kanban Code attribute provider for the LangWatch Claude Code plugin.
    // Prints the Kanban conversation a prompt came from and the card the
    // session runs on, read from the UserPromptSubmit payload on stdin.
    let input = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (chunk) => { input += chunk; });
    process.stdin.on("end", () => {
      const out = {};
      const card = process.env.KANBAN_CARD_ID;
      if (card) out["kanban.card"] = card;
      let prompt = "";
      try { prompt = String(JSON.parse(input).prompt ?? ""); } catch {}
      const m = /^\[conversation ([a-z0-9-]{1,64})(?: "([^"\n]*)")?[,\]]/.exec(prompt);
      if (m && m[1].includes("-")) {
        out["kanban.conversation"] = m[1];
        if (m[2]) out["kanban.conversation_title"] = m[2].slice(0, 200);
      }
      process.stdout.write(JSON.stringify(out));
    });

    """#
}
