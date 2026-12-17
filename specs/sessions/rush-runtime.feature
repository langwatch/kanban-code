Feature: rush session runtime
  As a developer running Claude Code cards
  I want a card's Claude session to run on a rush host instead of tmux
  So that it keeps running in the background and shows as rush in the card

  # The session name of a rush card is `rush-<id>`, where the id is the
  # first 8 hex characters of the Claude session id. Every layer routes by
  # that name alone: the app, the kanban CLI and the card terminal. rush was
  # named agtop before; hosts started then keep the name `agtop-<id>`.

  Background:
    Given rush is installed
    And Settings > Assistants > Claude Code > "Run sessions in" is "rush"

  Scenario: Launching a card on rush
    When I launch a card with a prompt
    Then Kanban Code runs "rush session start" with a new session id, the prompt and its images
    And it passes the absolute path of claude with "--binary"
    And the hosted Claude gets KANBAN_CARD_ID set to the card
    And the card's session name is "rush-<id>", also given to the host as "--meta kanban_session=rush-<id>"
    And the card links the transcript at ~/.claude/projects/<cwd>/<session id>.jsonl without polling for it

  Scenario: A host rush restarts later still finds claude
    Given a card running on rush, started from an app whose PATH finds claude under nvm
    When rush restarts the host from a process with a bare PATH
    Then the host runs the claude path it was started with

  Scenario: Cards from before the rename keep working
    Given a card whose session name is "agtop-<id>"
    And its host was started without "kanban_session" in its meta
    When the board scans sessions
    Then the host is listed as "agtop-<id>" and the card stays live
    And messages, the terminal and vault callers reach that host as before

  Scenario: Settings and remote boards keep the old wire name
    Given Claude Code runs on rush
    Then the settings file stores the runtime as "agtop"
    And remote boards send a rush card's runtime as "agtop" and its queued prompt ids as "agtop-<n>-<hash>"
    And "rush" is read as the same runtime and prompt id prefix

  Scenario: Launching with a worktree
    When I launch a card with a worktree named "fix-login"
    Then Kanban Code creates the worktree at <repo>/.claude/worktrees/fix-login
    And rush starts in that worktree

  Scenario: Resuming a card on rush
    Given a card whose Claude session ended
    When I resume it
    Then tmux sessions of that Claude session are stopped
    And Kanban Code runs "rush session start --resume" for it
    And a live host is reused as it is

  Scenario: The card terminal shows one rush session
    Given a card running on rush
    When I open the card
    Then the terminal runs "rush open <id>" ("agtop open <id> --solo" where only agtop is installed)
    And it shows that session alone, with no agent list and no header
    And the scroll wheel goes to rush, not to tmux copy-mode
    And quitting rush opens it again, the host keeps running

  Scenario: Messages reach a rush session
    Given a card running on rush
    When a queued prompt, a DM or a channel message is sent to it
    Then it is delivered with "rush session send", which rush queues while a turn runs
    And an interrupting send uses "--now"
    And images are sent as files with "--image"

  Scenario: An idle rush session stays live
    Given a card running on rush
    When rush stops Claude after its idle timeout and the SessionEnd hook fires
    Then the card keeps its terminal, because the host is still alive
    And the next message starts Claude again with --resume

  Scenario: Self-compact from inside a rush session
    Given a card running on rush
    When the session runs "kanban self-compact 'carry on'"
    Then the CLI interrupts the turn, sends "/compact" and then "carry on" through rush

  Scenario Outline: Cards that stay on tmux
    Given <case>
    When the card launches or resumes
    Then it runs on tmux

    Examples:
      | case                                          |
      | a Gemini card                                 |
      | a card that runs on a remote machine          |
      | a launch with a command edited in the dialog  |
      | rush is not installed (an error says so)      |

  Scenario: Launching a Codex card on rush
    Given Settings > Assistants > Codex CLI > "Run sessions in" is "rush"
    When I launch a Codex card with skipped permissions
    Then Kanban Code runs "rush session start --agent codex --permission-mode full-access"
    And it passes the absolute path of codex with "--binary"
    # rush runs Codex read-only on any other mode, bypassPermissions included.

  Scenario: A Codex card follows the thread its host runs
    Given a Codex card running on rush host "rush-feda5de5"
    When Codex starts a thread of its own id, or its TUI moves on to a new one
    Then the card's session becomes that thread and links its rollout file
    And the card keeps the session name "rush-feda5de5"

  Scenario: Resuming a Codex card from tmux on rush
    Given a Codex card on tmux whose session is the Codex thread <thread id>
    And Codex CLI runs sessions in rush
    When the card resumes
    Then its tmux session is stopped
    And rush runs "rush session start --agent codex --session-id <thread id> --resume --permission-mode full-access"

  Scenario: A command template wraps rush's Claude
    Given the Claude launch command is "langwatch ${cli_command}"
    When a card launches on rush
    Then rush runs a script that execs "langwatch claude" with rush's arguments

  Scenario: Extra terminals stay on tmux
    Given a card running on rush
    When I open a new terminal tab on it
    Then that tab is a tmux shell

  # Run in: one card picks its runtime, over the machine's setting.

  Scenario: The New Task dialog picks where one card runs
    Given Codex CLI runs sessions in tmux on this Mac
    When I open New Task with Codex CLI as the assistant
    Then a "Run in" row under "Assistant" offers "tmux (machine default)", "rush" and "tmux"
    When I pick "rush"
    Then the Command box shows "rush session start --cwd <project> --session-id <new-session-id> --agent codex --prompt-file - --permission-mode full-access --binary <codex path>"
    And it cannot be edited, since rush takes no command line
    When I create the card
    Then it starts on rush, and resumes, reconciles and moves to another master keep "rush"

  Scenario: A card picked for tmux stays on tmux where the machine runs rush
    Given Codex CLI runs sessions in rush on the machine
    When a Codex card picked for "tmux" launches or resumes
    Then it runs on tmux with the tmux command the dialog showed

  Scenario: The machine default of a card that runs on another master
    Given the peer master "rchaves-platform" runs Codex on rush
    When I pick "Run on: rchaves-platform" with Codex CLI
    Then "Run in" offers "rush (machine default)"
    And a peer master from before this reports nothing, so the entry reads "Machine default"
    And the Command box says that machine runs its own default and shows the tmux command

  Scenario Outline: Run in is off where only tmux runs
    Given <case>
    Then "Run in" is off and says why, and the card runs on tmux

    Examples:
      | case                                               |
      | the command was edited in the dialog (a link puts the default command back) |
      | the card runs on a boxd machine                    |
      | the card runs on a mutagen remote                  |

  Scenario: rush picked where rush is not installed
    Given rush is not installed on this Mac
    When I pick "rush" for a card that runs here
    Then the Command box says the card runs on tmux and shows the tmux command

  Scenario: Gemini cards have no Run in row
    When I pick Gemini CLI as the assistant
    Then there is no "Run in" row

  Scenario: The remote API and CLI pick the runtime
    When I run "kanban remote task --project app --assistant codex --runtime rush 'reply ok'"
    Then POST /v1/tasks gets "runtime": "rush" and the card runs on rush
    And "--runtime docker" is refused before anything is sent

  Scenario: The phone picks the assistant and where the card runs
    Given the master "rchaves-platform" runs Claude Code on rush and Codex on tmux
    When I open New task on the phone and pick that machine
    Then "Assistant" shows its default assistant and "Run in" shows "rush"
    When I pick Codex
    Then "Run in" goes back to that machine's default for Codex, "tmux"
    When I pick Gemini
    Then there is no "Run in" row
    When I launch
    Then POST /v1/tasks gets the picked "assistant" and "runtime"
    And a master from before this reports no defaults, so both rows offer "Default", which sends nothing
