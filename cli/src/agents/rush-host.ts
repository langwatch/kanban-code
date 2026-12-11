import { execFileSync } from "node:child_process";
import { findRush, rushIdFromSessionName } from "../data.js";
import { ensureSessionDir, isMissingCwdError, missingSessionDirMessage } from "../git.js";
import type { Runtime } from "./runtime.js";

/// Agents on a rush host are found by these host metas: the session name the
/// card uses, and the slug of the agent that owns the host.
export const RUSH_SESSION_META = "kanban_session";
export const RUSH_AGENT_META = "kanban_agent";
export const RUSH_CARD_META = "kanban_card";

/// A rush host as `rush session list --json` and `rush session start --json`
/// print it. Only the fields the agents engine reads.
export interface RushHostInfo {
  id: string;
  sessionId: string;
  cwd?: string;
  name?: string;
  /// starting, working, blocked, idle or stopped.
  state?: string;
  /// What a blocked host waits on: "asks: <question>" for a question, or the
  /// tool call it wants permission for.
  needs?: string;
  alive?: boolean;
  /// A host that went to rest after a turn: not running, and woken by the
  /// next message sent to it.
  sleeping?: boolean;
  meta?: Record<string, string> | null;
  /// Why the agent last exited, when it failed.
  error?: string;
  /// When rush last changed the host's record.
  updatedAt?: string;
  /// When the turn under way, or the last one, began.
  turnBegan?: string;
  /// When its last turn ended, null before the first.
  lastReplyAt?: string | null;
}

/// The id rush gives a host started on `sessionId`: its first eight hex
/// digits, dashes left out.
export function rushHostId(sessionId: string): string {
  return sessionId.replaceAll("-", "").slice(0, 8);
}

/// The card session name of the host started on `sessionId`.
export function rushSessionNameFor(sessionId: string): string {
  return `rush-${rushHostId(sessionId)}`;
}

/// A host that is running, or resting until its next message: either way the
/// agent is in place and must not be started again.
export function rushHostInPlace(host: RushHostInfo): boolean {
  return !!host.alive || (!!host.sleeping && host.state !== "stopped");
}

/// The question a blocked host waits on, if it waits on one.
export function rushPendingQuestion(host: RushHostInfo): string | undefined {
  if (host.state !== "blocked" || !host.needs) return undefined;
  const m = /^asks: (.*)$/s.exec(host.needs);
  return m ? m[1].trim() : undefined;
}

/// The environment rush runs with. RUSH_SESSION is left out: rush makes a
/// session started from another rush session's shell that session's
/// subagent, and an agent from agents.yaml is a session of its own.
function rushEnv(): NodeJS.ProcessEnv {
  const env = { ...process.env };
  delete env.RUSH_SESSION;
  return env;
}

function runRush(args: string[], input?: string): string {
  return execFileSync(findRush(), args, {
    encoding: "utf-8",
    env: rushEnv(),
    input,
    stdio: ["pipe", "pipe", "pipe"],
    timeout: 60_000,
  });
}

/// The JSON a rush command printed, also when it exited non-zero: with
/// --json rush prints `{"error": ...}` on failure.
function parseJsonOut<T>(fn: () => string): T {
  let out: string;
  try {
    out = fn();
  } catch (e: any) {
    const stdout = typeof e?.stdout === "string" ? e.stdout : e?.stdout?.toString?.() ?? "";
    const stderr = typeof e?.stderr === "string" ? e.stderr : e?.stderr?.toString?.() ?? "";
    let reason = stderr.trim() || String(e?.message ?? e);
    try {
      const parsed = JSON.parse(stdout.trim());
      if (parsed?.error) reason = parsed.error;
    } catch {
      // not JSON: the stderr says why
    }
    throw new Error(reason);
  }
  const parsed = JSON.parse(out.trim() || "null");
  if (parsed && typeof parsed === "object" && "error" in parsed && parsed.error) {
    throw new Error(String(parsed.error));
  }
  return parsed as T;
}

/// Every host whose metas match, running or not. Empty when rush is missing.
export function listRushHosts(meta: Record<string, string> = {}): RushHostInfo[] {
  const args = ["session", "list", "--json"];
  for (const [k, v] of Object.entries(meta)) args.push("--meta", `${k}=${v}`);
  try {
    return parseJsonOut<RushHostInfo[] | null>(() => runRush(args)) ?? [];
  } catch {
    return [];
  }
}

/// One host as `rush session info --json` prints it, or undefined when there
/// is none.
export function rushHostInfo(id: string): RushHostInfo | undefined {
  try {
    return parseJsonOut<RushHostInfo>(() => runRush(["session", "info", id, "--json"]));
  } catch {
    return undefined;
  }
}

/// The hosts started for an agent.
export function listAgentRushHosts(slug: string): RushHostInfo[] {
  return listRushHosts({ [RUSH_AGENT_META]: slug });
}

/// What a hosted Claude needs in its environment besides the caller's.
/// Claude refuses --dangerously-skip-permissions as root unless it is told
/// it runs in a sandbox, and the master sets the same for every session it
/// starts on a root host; without it the agent exits on its first message.
export function rushAgentEnv(
  base: Record<string, string>,
  uid: number | undefined = process.getuid?.()
): Record<string, string> {
  return uid === 0 ? { IS_SANDBOX: "1", ...base } : { ...base };
}

/// The `--permission-mode` that lets an agent run without asking. rush takes
/// Claude's own mode name for Claude; for Codex it knows read-only, auto and
/// full-access, and only full-access can write.
export function rushFullAccessMode(agent: Runtime): string {
  return agent === "codex" ? "full-access" : "bypassPermissions";
}

export interface RushStartOptions {
  /// The agent rush runs. Default claude.
  agent?: Runtime;
  cwd: string;
  sessionId: string;
  resume: boolean;
  name: string;
  model?: string;
  permissionMode?: string;
  binary?: string;
  env: Record<string, string>;
  meta: Record<string, string>;
  /// The first message, delivered as the host starts (read from stdin).
  prompt?: string;
}

/// The argv of `rush session start` for a Claude or Codex agent.
export function rushStartArgs(o: RushStartOptions): string[] {
  const args = ["session", "start", "--agent", o.agent ?? "claude", "--cwd", o.cwd, "--session-id", o.sessionId];
  if (o.resume) args.push("--resume");
  args.push("--name", o.name);
  if (o.permissionMode) args.push("--permission-mode", o.permissionMode);
  if (o.model) args.push("--model", o.model);
  if (o.binary) args.push("--binary", o.binary);
  if (o.prompt !== undefined) args.push("--prompt-file", "-");
  for (const [k, v] of Object.entries(o.env)) args.push("--env", `${k}=${v}`);
  for (const [k, v] of Object.entries(o.meta)) args.push("--meta", `${k}=${v}`);
  args.push("--json");
  return args;
}

/// Start (or bring back) a host and return it as rush reports it. A worktree
/// deleted under it is added again at the same path first.
export function startRushHost(o: RushStartOptions): RushHostInfo {
  const dir = ensureSessionDir(o.cwd);
  if (dir.kind === "failed") throw new Error(missingSessionDirMessage(o.cwd, dir));
  try {
    return parseJsonOut<RushHostInfo>(() => runRush(rushStartArgs(o), o.prompt));
  } catch (e: any) {
    if (isMissingCwdError(String(e?.message ?? e))) throw new Error(missingSessionDirMessage(o.cwd, dir));
    throw e;
  }
}

/// Stop a host. A host already stopped is fine.
export function stopRushHost(id: string): { ok: boolean; error?: string } {
  try {
    runRush(["session", "stop", id]);
    return { ok: true };
  } catch (e: any) {
    return { ok: false, error: String(e?.stderr || e?.message || e) };
  }
}

/// Send a message to a host: queued behind a turn under way, or waking a
/// resting host.
export function sendRushMessage(id: string, text: string): void {
  runRush(["session", "send", id], text);
}

/// Answer the question a host waits on.
export function answerRushHost(id: string, text: string): { ok: boolean; error?: string } {
  try {
    runRush(["session", "answer", id], text);
    return { ok: true };
  } catch (e: any) {
    return { ok: false, error: String(e?.stderr || e?.message || e) };
  }
}

/// What `rushDeliveryProblem` reads and waits with, so a test can stage a host.
export interface RushDeliveryIO {
  info(id: string): RushHostInfo | undefined;
  sleep(ms: number): void;
  now(): number;
}

const REAL_DELIVERY_IO: RushDeliveryIO = {
  info: rushHostInfo,
  sleep: (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms),
  now: () => Date.now(),
};

/// How long a turn has to keep running before the message counts as taken.
/// An agent that cannot start (a refused flag, a missing login) exits within
/// a second or two of being woken.
const DELIVERY_SETTLE_MS = 4_000;

/// Whether a message sent to a rush host at `sentAt` reached an agent that
/// works on it. `rush session send` answers once the message is in the
/// host's inbox, before the host wakes its agent, so an agent that exits at
/// once still reads as sent. Returns why it failed, or undefined when the
/// agent took it, or when nothing went wrong in `timeoutMs`.
export function rushDeliveryProblem(
  id: string,
  sentAt: number,
  { timeoutMs = 30_000, pollMs = 500, io = REAL_DELIVERY_IO }: { timeoutMs?: number; pollMs?: number; io?: RushDeliveryIO } = {}
): string | undefined {
  const since = (stamp?: string | null) => (stamp ? Date.parse(stamp) >= sentAt - 1_000 : false);
  const deadline = io.now() + timeoutMs;
  for (;;) {
    const host = io.info(id);
    if (host) {
      const running = host.state === "working" || host.state === "blocked" || host.state === "starting";
      if (since(host.lastReplyAt)) return undefined;
      if (!running && host.error && since(host.updatedAt)) return host.error;
      // An agent that has kept a turn going for a while is up: the message
      // is its, or waits in rush's queue behind the turn under way.
      if (running && host.turnBegan && io.now() - Date.parse(host.turnBegan) >= DELIVERY_SETTLE_MS) return undefined;
    }
    if (io.now() >= deadline) return undefined;
    io.sleep(pollMs);
  }
}

/// A send to a rush host made at `sentAt`, failed when the host's agent did
/// not take the message. Other sessions pass through as they are.
export function checkRushDelivery(
  sessionName: string,
  result: { ok: boolean; error?: string },
  sentAt: number,
  check: (id: string, sentAt: number) => string | undefined = rushDeliveryProblem
): { ok: boolean; error?: string } {
  const id = rushIdFromSessionName(sessionName);
  if (!result.ok || !id) return result;
  const problem = check(id, sentAt);
  return problem
    ? { ok: false, error: `rush host ${id} took the message, but its agent exited before working on it: ${problem}` }
    : result;
}
