import { readFileSync, writeFileSync, mkdirSync, existsSync, chmodSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { kanbanHome, claudeSettingsPath } from "./paths.js";
import { sortedStringify } from "./cards.js";
import { installAttributeProvider } from "./langwatch-attributes.js";

/// Claude Code hook events the runtime relies on. Stop drives auto-send;
/// UserPromptSubmit lets the daemon detect a human/relay prompt; SubagentStart
/// and SubagentStop say what still runs under a session after its own turn
/// ended; the rest feed activity tracking. Mirrors the Swift HookManager.
export const HOOK_EVENTS = [
  "Stop",
  "Notification",
  "SessionStart",
  "SessionEnd",
  "UserPromptSubmit",
  "SubagentStart",
  "SubagentStop",
];

/// Codex hook events we register (Codex exposes the same names; we only need the
/// subset that drives the daemon: Stop for auto-send, UserPromptSubmit for the
/// Slack receipt mirror, SessionStart/Stop for activity).
export const CODEX_HOOK_EVENTS = ["SessionStart", "UserPromptSubmit", "Stop"];

function codexConfigDir(): string {
  return process.env.CODEX_HOME ?? join(homedir(), ".codex");
}

function codexHooksPath(): string {
  return join(codexConfigDir(), "hooks.json");
}

function defaultHookScriptPath(): string {
  return join(kanbanHome(), "hook.sh");
}

/// Appends one timestamped line per hook event to hook-events.jsonl. No jq
/// dependency (lightweight grep parsing). Honors KANBAN_CODE_HOME so the same
/// script works in tests and in alternate deployments.
const HOOK_SCRIPT = `#!/usr/bin/env bash
# Kanban hook handler. Receives JSON on stdin from Claude Code or Codex hooks and
# appends a timestamped event line to <kanban-home>/hook-events.jsonl.
set -euo pipefail

EVENTS_DIR="\${KANBAN_CODE_HOME:-\$HOME/.kanban-code}"
EVENTS_FILE="\${EVENTS_DIR}/hook-events.jsonl"
mkdir -p "$EVENTS_DIR"

input=$(cat)

session_id=$(echo "$input" | grep -o '"session_id":"[^"]*"' | head -1 | cut -d'"' -f4)
hook_event=$(echo "$input" | grep -o '"hook_event_name":"[^"]*"' | head -1 | cut -d'"' -f4)
transcript=$(echo "$input" | grep -o '"transcript_path":"[^"]*"' | head -1 | cut -d'"' -f4)

if [ -z "$session_id" ]; then
    session_id=$(echo "$input" | grep -o '"sessionId":"[^"]*"' | head -1 | cut -d'"' -f4)
fi
# The launcher exports KANBAN_SESSION_ID (the stable uuidv5 of the slug) into the
# session, so events correlate to the agent's card regardless of the id the
# runtime mints internally. This is what lets Codex (which generates its own
# session id) share the daemon/bridge correlation path with Claude.
if [ -n "\${KANBAN_SESSION_ID:-}" ]; then
    session_id="\$KANBAN_SESSION_ID"
fi
[ -z "$session_id" ] && exit 0

# For UserPromptSubmit, capture the whole payload (base64, so the prompt's
# quotes/newlines survive) so the daemon can mirror the exact text the agent
# received once receipt is confirmed.
payload_b64=""
if [ "$hook_event" = "UserPromptSubmit" ] || [ "$hook_event" = "Notification" ]; then
    payload_b64=$(printf '%s' "$input" | base64 | tr -d '\\n')
fi

timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
printf '{"sessionId":"%s","event":"%s","timestamp":"%s","transcriptPath":"%s","payloadB64":"%s"}\\n' \\
    "$session_id" "$hook_event" "$timestamp" "$transcript" "$payload_b64" >> "$EVENTS_FILE"
`;

/// Captures Claude Code's context/token usage per session into
/// <kanban-home>/context/<sessionId>.json after each assistant response.
const STATUSLINE_SCRIPT = `#!/usr/bin/env bash
# Kanban Code statusline - captures context/token usage per session.
set -euo pipefail

CONTEXT_DIR="\${KANBAN_CODE_HOME:-\$HOME/.kanban-code}/context"
mkdir -p "$CONTEXT_DIR"

input=$(cat)

session_id=$(echo "$input" | grep -oE '"session_id":"[^"]*"' | head -1 | cut -d'"' -f4)
[ -z "$session_id" ] && exit 0

used_pct=$(echo "$input" | grep -oE '"used_percentage":[0-9.]+' | head -1 | cut -d: -f2)
ctx_size=$(echo "$input" | grep -oE '"context_window_size":[0-9]+' | head -1 | cut -d: -f2)
input_tokens=$(echo "$input" | grep -oE '"total_input_tokens":[0-9]+' | head -1 | cut -d: -f2)
output_tokens=$(echo "$input" | grep -oE '"total_output_tokens":[0-9]+' | head -1 | cut -d: -f2)
cost=$(echo "$input" | grep -oE '"total_cost_usd":[0-9.]+' | head -1 | cut -d: -f2)
model=$(echo "$input" | grep -oE '"display_name":"[^"]*"' | head -1 | cut -d'"' -f4)

tmp_file="\${CONTEXT_DIR}/.\${session_id}.tmp"
out_file="\${CONTEXT_DIR}/\${session_id}.json"
printf '{"usedPercentage":%s,"contextWindowSize":%s,"totalInputTokens":%s,"totalOutputTokens":%s,"totalCostUsd":%s,"model":"%s"}' \\
    "\${used_pct:-0}" "\${ctx_size:-0}" "\${input_tokens:-0}" "\${output_tokens:-0}" "\${cost:-0}" "\${model:-}" > "$tmp_file"
mv -f "$tmp_file" "$out_file"
printf ''
`;

export interface InstallHooksOptions {
  settingsPath?: string;
  hookScriptPath?: string;
  statuslinePath?: string;
}

export interface InstallHooksResult {
  settingsPath: string;
  hookScriptPath: string;
  statuslinePath: string;
  events: string[];
}

function deployScript(path: string, content: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
  chmodSync(path, 0o755);
}

function readJson(path: string): Record<string, any> {
  if (!existsSync(path)) return {};
  try {
    return JSON.parse(readFileSync(path, "utf-8")) ?? {};
  } catch {
    return {};
  }
}

/// A command that runs the Kanban hook script, from any kanban home.
export function isKanbanHookCommand(command: unknown): boolean {
  return typeof command === "string" && /(^|\/)\.kanban-code\/hook\.sh$/.test(command.trim());
}

/// Drops repeats of a Kanban Code hook entry: an entry identical to one
/// earlier in its event (same group or another), and a second call of the
/// hook script in an event that already calls it. Other tools' entries are
/// never touched, and a group left empty goes. Returns how many it dropped.
export function dedupeKanbanHooks(hooks: Record<string, any[]>, hookScriptPath?: string): number {
  const isHookScript = (command: string) => command === hookScriptPath || isKanbanHookCommand(command);
  let dropped = 0;
  for (const [event, groups] of Object.entries(hooks)) {
    if (!Array.isArray(groups)) continue;
    const seen = new Set<string>();
    let hookScriptSeen = false;
    const kept: any[] = [];
    for (const group of groups) {
      if (!Array.isArray(group?.hooks)) {
        kept.push(group);
        continue;
      }
      const entries = group.hooks.filter((h: any) => {
        const command = typeof h?.command === "string" ? h.command : "";
        if (!command.includes(".kanban-code/") && !isHookScript(command)) return true;
        const key = JSON.stringify([group.matcher ?? "", sortedStringifyEntry(h)]);
        const repeatsScript = isHookScript(command) && hookScriptSeen;
        if (seen.has(key) || repeatsScript) {
          dropped++;
          return false;
        }
        seen.add(key);
        if (isHookScript(command)) hookScriptSeen = true;
        return true;
      });
      if (entries.length > 0 || group.hooks.length === 0) kept.push({ ...group, hooks: entries });
    }
    hooks[event] = kept;
  }
  return dropped;
}

function sortedStringifyEntry(entry: any): string {
  return JSON.stringify(entry, Object.keys(entry ?? {}).sort());
}

/// Install Claude Code hooks + statusline for headless operation. Idempotent:
/// the hook command is added to each event only if no Kanban hook call is
/// there yet, repeated Kanban entries are dropped, and the statusline is set only if not already ours. Mirrors HookManager.install.
export function installHooks(opts: InstallHooksOptions = {}): InstallHooksResult {
  const settingsPath = opts.settingsPath ?? claudeSettingsPath();
  const hookScriptPath = opts.hookScriptPath ?? defaultHookScriptPath();
  const statuslinePath = opts.statuslinePath ?? join(kanbanHome(), "statusline.sh");

  deployScript(hookScriptPath, HOOK_SCRIPT);
  deployScript(statuslinePath, STATUSLINE_SCRIPT);
  // LangWatch, when set up here, tags each turn with its conversation.
  installAttributeProvider();

  const root = readJson(settingsPath);
  const hooks = (root.hooks ?? {}) as Record<string, any[]>;
  const hookEntry = { type: "command", command: hookScriptPath };

  for (const event of HOOK_EVENTS) {
    const groups: any[] = Array.isArray(hooks[event]) ? hooks[event] : [];
    // Any call of a Kanban hook script counts, whatever home it names: a
    // settings file mirrored from another machine, or written under another
    // kanban home, already calls it, and adding ours next to it would run
    // the hook twice (and turn into two identical entries once a mirror
    // rewrites both paths to the same home).
    const present = groups.some((g) =>
      (g?.hooks ?? []).some((h: any) => h?.command === hookScriptPath || isKanbanHookCommand(h?.command))
    );
    if (!present) {
      if (groups.length === 0) {
        groups.push({ matcher: "", hooks: [hookEntry] });
      } else {
        groups[0].hooks = [...(groups[0].hooks ?? []), hookEntry];
      }
    }
    hooks[event] = groups;
  }
  dedupeKanbanHooks(hooks, hookScriptPath);
  root.hooks = hooks;

  if (root.statusLine?.command !== statuslinePath) {
    root.statusLine = { type: "command", command: statuslinePath };
  }

  mkdirSync(dirname(settingsPath), { recursive: true });
  writeFileSync(settingsPath, sortedStringify(root));

  // NOTE: Codex hooks are intentionally NOT installed here. Codex 0.134.0 gates
  // command hooks behind an interactive trust prompt that --dangerously-bypass-
  // hook-trust does not reliably suppress in the inline TUI, which hangs the
  // headless session on a modal. Codex agents are instead mirrored to Slack via
  // their rollout transcript (see findCodexRollout / formatCodexRolloutLines in
  // the bridge), and steered via tmux paste, so no Codex hooks are needed.
  // installCodexHooks() remains available for when Codex honors trust bypass.

  return { settingsPath, hookScriptPath, statuslinePath, events: HOOK_EVENTS };
}

export interface InstallCodexHooksOptions {
  hooksPath?: string;
  hookScriptPath?: string;
}

/// Install Codex hooks (~/.codex/hooks.json) pointing at the shared hook.sh.
/// Idempotent and additive: preserves any other registered hooks for each event.
export function installCodexHooks(opts: InstallCodexHooksOptions = {}): { hooksPath: string; events: string[] } {
  const hooksPath = opts.hooksPath ?? codexHooksPath();
  const hookScriptPath = opts.hookScriptPath ?? defaultHookScriptPath();
  deployScript(hookScriptPath, HOOK_SCRIPT);

  // Codex's hooks.json nests events under a top-level "hooks" key (mirrors the
  // config.toml [hooks] table); without the wrapper Codex ignores the file.
  const root = readJson(hooksPath);
  const hooks = (root.hooks ?? {}) as Record<string, any[]>;
  const hookEntry = { type: "command", command: hookScriptPath };
  for (const event of CODEX_HOOK_EVENTS) {
    const groups: any[] = Array.isArray(hooks[event]) ? hooks[event] : [];
    const present = groups.some((g) => (g?.hooks ?? []).some((h: any) => h?.command === hookScriptPath));
    if (!present) {
      if (groups.length === 0) groups.push({ hooks: [hookEntry] });
      else groups[0].hooks = [...(groups[0].hooks ?? []), hookEntry];
    }
    hooks[event] = groups;
  }
  root.hooks = hooks;

  mkdirSync(dirname(hooksPath), { recursive: true });
  writeFileSync(hooksPath, sortedStringify(root));
  return { hooksPath, events: CODEX_HOOK_EVENTS };
}

/// True if our hook script is registered for every required event.
export function areHooksInstalled(settingsPath?: string, hookScriptPath?: string): boolean {
  const root = readJson(settingsPath ?? claudeSettingsPath());
  const hooks = (root.hooks ?? {}) as Record<string, any[]>;
  const path = hookScriptPath ?? defaultHookScriptPath();
  return HOOK_EVENTS.every((event) =>
    (hooks[event] ?? []).some((g: any) => (g?.hooks ?? []).some((h: any) => h?.command === path))
  );
}
