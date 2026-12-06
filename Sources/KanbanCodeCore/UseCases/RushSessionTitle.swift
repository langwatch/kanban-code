import Foundation

/// Keeps the Claude session of a rush card named after the card title.
///
/// rush has no rename command and keeps the `--name` it was started with,
/// so a live host is renamed with Claude's own `/rename`, sent like a
/// message. Claude runs a slash command as a local command: it never
/// reaches the model and starts no turn. Sent mid-turn, it waits in
/// Claude's queue and runs when the turn ends. The title lands in the
/// transcript as a `custom-title` entry, and a later `--resume` keeps it.
/// A stopped host gets the title from `--name` when it starts again.
public enum RushSessionTitle {
    /// The message that renames the session to `title`, or nil when the
    /// title is blank (a bare `/rename` makes Claude pick a name itself).
    public static func renameCommand(_ title: String) -> String? {
        let line = title
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return line.isEmpty ? nil : "/rename \(line)"
    }

    /// The rename to send after a card changed from `before` to `after`:
    /// when this master runs the card's rush host and either the title
    /// changed or a host was just attached to the card (a session adopted
    /// into it). `force` sends it for an unchanged title too, and while the
    /// card launches, for a rename the user made. Otherwise a card still
    /// launching gets its title from `--name`.
    public static func effects(before: Link?, after: Link, localMachine: String, force: Bool = false) -> [Effect] {
        guard LinkSync.isOwnedLocally(after, localMachine: localMachine),
              force || after.isLaunching != true,
              let sessionName = after.tmuxLink?.sessionName,
              RushSessionName.rushId(fromName: sessionName) != nil,
              let name = after.name, renameCommand(name) != nil
        else { return [] }
        let renamed = before?.name != after.name
        let attached = before?.tmuxLink?.sessionName != sessionName
        guard force || renamed || attached else { return [] }
        return [.renameRushSession(sessionName: sessionName, title: name)]
    }
}

extension RushSessionTitle {
    /// `effects` for a reducer: leaves out a rename the host already got
    /// (unless `force`) and records the one it sends.
    static func reduce(state: AppState, before: Link?, after: Link, force: Bool = false) -> [Effect] {
        let effects = effects(before: before, after: after, localMachine: state.localMachineId, force: force)
        guard case .renameRushSession(let sessionName, let title)? = effects.first else { return [] }
        if !force, state.rushSessionTitles[sessionName] == title { return [] }
        state.rushSessionTitles[sessionName] = title
        return effects
    }

    /// Notes the title a host Kanban started got from `--name`.
    static func recordStarted(state: AppState, sessionName: String, title: String?) {
        guard RushSessionName.rushId(fromName: sessionName) != nil,
              let title, renameCommand(title) != nil else { return }
        state.rushSessionTitles[sessionName] = title
    }
}
