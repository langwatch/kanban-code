import Testing
import Foundation
@testable import KanbanCodeCore

private func card(
    _ id: String = "card_a",
    name: String? = "Card",
    owner: String? = nil,
    tmux: String? = "rush-9158b6ea",
    launching: Bool? = nil
) -> Link {
    Link(
        id: id,
        name: name,
        projectPath: "/p",
        column: .inProgress,
        source: .manual,
        sessionLink: SessionLink(sessionId: "9158b6ea-58ec-4e0c-aebd-f3745ccf7283"),
        tmuxLink: tmux.map { TmuxLink(sessionName: $0) },
        isLaunching: launching,
        ownerMachine: owner
    )
}

private func state(machine: String, _ links: [Link]) -> AppState {
    let s = AppState()
    s.localMachineId = machine
    for link in links { s.links[link.id] = link }
    s.loadSyncState(tombstones: [])
    s.rebuildCards()
    return s
}

private func renames(_ effects: [Effect]) -> [String] {
    effects.compactMap {
        if case .renameRushSession(let session, let title) = $0 { return "\(session)=\(title)" }
        return nil
    }
}

@Suite("Rush session title")
struct RushSessionTitleTests {
    @Test("the rename command is one line and never bare")
    func renameCommand() {
        #expect(RushSessionTitle.renameCommand("The Laze OG") == "/rename The Laze OG")
        #expect(RushSessionTitle.renameCommand("  two\nlines  ") == "/rename two lines")
        #expect(RushSessionTitle.renameCommand(" \n ") == nil)
    }

    @Test("renaming a card renames its live rush session")
    func renameCardRenamesRushSession() {
        let s = state(machine: "M", [card()])
        let effects = Reducer.reduce(state: s, action: .renameCard(cardId: "card_a", name: "New title"))
        #expect(renames(effects) == ["rush-9158b6ea=New title"])
        #expect(s.rushSessionTitles["rush-9158b6ea"] == "New title")
    }

    @Test("renaming to the same title sends it again, to fix a session out of step")
    func renameCardSameTitle() {
        let s = state(machine: "M", [card(name: "Same")])
        let effects = Reducer.reduce(state: s, action: .renameCard(cardId: "card_a", name: "Same"))
        #expect(renames(effects) == ["rush-9158b6ea=Same"])
    }

    @Test("a tmux card, a card another master runs and a blank title send nothing")
    func renameSkips() {
        let tmux = state(machine: "M", [card(tmux: "card-abc")])
        #expect(renames(Reducer.reduce(state: tmux, action: .renameCard(cardId: "card_a", name: "x"))).isEmpty)
        let foreign = state(machine: "M", [card(owner: "B")])
        #expect(renames(Reducer.reduce(state: foreign, action: .renameCard(cardId: "card_a", name: "x"))).isEmpty)
        let blank = state(machine: "M", [card()])
        #expect(renames(Reducer.reduce(state: blank, action: .renameCard(cardId: "card_a", name: "  "))).isEmpty)
    }

    @Test("a rename made on another master renames the session on the master that runs it")
    func peerRenameReachesOwner() {
        let mac = state(machine: "MAC", [card(owner: "BOX")])
        let box = state(machine: "BOX", [card(owner: "BOX")])
        let macEffects = Reducer.reduce(state: mac, action: .renameCard(cardId: "card_a", name: "The Laze OG"))
        #expect(renames(macEffects).isEmpty)
        let page = mac.linksPage(machine: MachineIdentity(id: "MAC", name: "mac"), since: nil, epoch: nil).links
        let boxEffects = Reducer.reduce(state: box, action: .peerLinksMerged(peer: "MAC", links: page))
        #expect(box.links["card_a"]?.name == "The Laze OG")
        #expect(renames(boxEffects) == ["rush-9158b6ea=The Laze OG"])
        // The same page again changes nothing and sends nothing.
        #expect(renames(Reducer.reduce(state: box, action: .peerLinksMerged(peer: "MAC", links: page))).isEmpty)
    }

    @Test("a rush host attached to a card takes its title, once")
    func attachedHostTakesTitle() {
        let before = card(name: "Adopted", tmux: nil)
        let after = card(name: "Adopted")
        let s = state(machine: "M", [before])
        #expect(renames(RushSessionTitle.reduce(state: s, before: before, after: after)) == ["rush-9158b6ea=Adopted"])
        // Dropped and attached again (the host stopped and came back): no second rename.
        #expect(RushSessionTitle.reduce(state: s, before: before, after: after).isEmpty)
    }

    @Test("a host Kanban started with --name is not renamed when attached again")
    func startedHostNotRenamed() {
        let s = state(machine: "M", [card(name: "Started", tmux: nil, launching: true)])
        _ = Reducer.reduce(state: s, action: .resumeCompleted(cardId: "card_a", tmuxName: "rush-9158b6ea", isRemote: false))
        #expect(s.rushSessionTitles["rush-9158b6ea"] == "Started")
        #expect(RushSessionTitle.reduce(state: s, before: card(name: "Started", tmux: nil), after: card(name: "Started")).isEmpty)
    }

    @Test("an unchanged card on a running host sends nothing")
    func unchangedSendsNothing() {
        let link = card()
        #expect(RushSessionTitle.effects(before: link, after: link, localMachine: "M").isEmpty)
        let launching = card(name: "x", tmux: "rush-9158b6ea", launching: true)
        #expect(RushSessionTitle.effects(before: card(name: "y"), after: launching, localMachine: "M").isEmpty)
    }
}
