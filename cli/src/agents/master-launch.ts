import { execFileSync } from "node:child_process";
import { dirname, resolve, sep } from "node:path";
import {
  RemoteCard,
  RemoteClient,
  RemoteClientConfig,
  RemoteHealth,
  RemoteProject,
  readClientConfig,
} from "../remote-client.js";
import { kanbanCodeIsRunning } from "../subagents.js";

/// A master keeps its board in memory and writes links.json from it, so a
/// card the CLI writes into that file while the master runs is overwritten
/// within seconds. With a master on this machine, `kanban launch` asks it
/// for the card and the session instead, through the same API as
/// `kanban remote task`.

export const TASK_CWD_FEATURE = "taskCwd";

/// The parts of the remote API a launch through the master uses.
export type MasterLaunchClient = Pick<RemoteClient, "health" | "board" | "searchCards" | "createTask" | "resume" | "prompt" | "card">;

export interface MasterLaunchOptions {
  slug: string;
  cwd: string;
  model?: string;
  prompt?: string;
  forceFresh: boolean;
}

export interface MasterLaunchResult {
  action: "noop-running" | "launched" | "resumed";
  via: "master";
  cardId: string;
  sessionId?: string | null;
  /// The card's session: `rush-<id>` on a rush host, a tmux name otherwise.
  /// Empty when the master had not named it yet.
  tmuxName: string;
  card: RemoteCard;
}

export interface MasterLaunchIO {
  /// The main checkout of the git repository `dir` is in, if any.
  repositoryRoot(dir: string): string | undefined;
  sleep(ms: number): Promise<void>;
}

const REAL_IO: MasterLaunchIO = {
  repositoryRoot: gitRepositoryRoot,
  sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
};

/// The URL of a master on this machine.
export function isLoopbackUrl(url: string): boolean {
  try {
    const host = new URL(url).hostname.replace(/^\[|\]$/g, "");
    return host === "127.0.0.1" || host === "localhost" || host === "::1";
  } catch {
    return false;
  }
}

/// How to reach the master running on this machine: undefined when none
/// runs; `{ client }` when one runs and the CLI is logged in to it;
/// `{ problem }` when one runs and the CLI cannot reach it.
export function localMaster(
  env: NodeJS.ProcessEnv = process.env,
  running: () => boolean = kanbanCodeIsRunning,
  config: RemoteClientConfig | undefined = readClientConfig()
): { client: RemoteClient } | { problem: string } | undefined {
  if (!running()) return undefined;
  const url = env.KANBAN_REMOTE_URL || config?.url;
  const token = env.KANBAN_REMOTE_TOKEN || config?.token;
  if (url && token && isLoopbackUrl(url)) return { client: new RemoteClient(url, token) };
  return {
    problem:
      "A Kanban Code master runs on this machine and keeps its own board, so a card written by this command would be lost. " +
      "Log the CLI in to it first: kanban remote login http://127.0.0.1:7780 --token <token>",
  };
}

/// Where a task for `cwd` goes: the project the master knows it by, and
/// the directory to run in when that is not the project checkout itself.
export function taskPlacement(
  cwd: string,
  projects: RemoteProject[],
  repositoryRoot: (dir: string) => string | undefined
): { project: RemoteProject; cwd?: string } | undefined {
  const dir = resolve(cwd);
  const exact = projects.find((p) => resolve(p.path) === dir);
  if (exact) return { project: exact };
  const inside = projects
    .filter((p) => dir.startsWith(resolve(p.path) + sep))
    .sort((a, b) => b.path.length - a.path.length)[0];
  if (inside) return { project: inside, cwd: dir };
  const root = repositoryRoot(dir);
  const ofRepo = root ? projects.find((p) => resolve(p.path) === resolve(root)) : undefined;
  return ofRepo ? { project: ofRepo, cwd: dir } : undefined;
}

/// The card this agent already has on the master: a live one first, then
/// the most recently active.
export function agentCard(cards: RemoteCard[], slug: string): RemoteCard | undefined {
  const mine = cards.filter((c) => c.title === slug && !c.archived);
  const byActivity = (c: RemoteCard) => Date.parse(c.lastActivity ?? c.updatedAt) || 0;
  return mine.sort((a, b) => Number(b.isLive) - Number(a.isLive) || byActivity(b) - byActivity(a))[0];
}

function primarySession(card: RemoteCard): string {
  return (card.terminals.find((t) => t.isPrimary) ?? card.terminals[0])?.sessionName ?? "";
}

/// Launch (or find, or resume) an agent's card through the master that runs
/// on this machine.
export async function launchThroughMaster(
  client: MasterLaunchClient,
  opts: MasterLaunchOptions,
  io: MasterLaunchIO = REAL_IO
): Promise<MasterLaunchResult> {
  const health: RemoteHealth = await client.health();
  const result = (action: MasterLaunchResult["action"], card: RemoteCard): MasterLaunchResult => ({
    action,
    via: "master",
    cardId: card.id,
    sessionId: card.sessionId,
    tmuxName: primarySession(card),
    card,
  });

  if (!opts.forceFresh) {
    const existing = agentCard((await client.searchCards(opts.slug, { limit: 50 })).cards, opts.slug);
    if (existing?.isLive) {
      if (opts.prompt !== undefined) await client.prompt(existing.id, { text: opts.prompt, mode: "queue" });
      return result("noop-running", existing);
    }
    if (existing?.sessionId) {
      await client.resume(existing.id);
      if (opts.prompt !== undefined) await client.prompt(existing.id, { text: opts.prompt, mode: "queue" });
      return result("resumed", await settled(client, existing.id, io));
    }
  }

  if (opts.prompt === undefined || !opts.prompt.trim()) {
    throw new Error(
      "A Kanban Code master runs on this machine, and it starts a session with its first message: " +
        "pass it with --prompt <text> or --prompt-file <path>."
    );
  }
  const board = await client.board();
  const placement = taskPlacement(opts.cwd, board.projects, io.repositoryRoot);
  if (!placement) {
    const known = board.projects.map((p) => p.path).join(", ") || "none";
    throw new Error(
      `${opts.cwd} is in no project the master on this machine knows (${known}). Add the project in Kanban Code first.`
    );
  }
  if (placement.cwd && !(health.features ?? []).includes(TASK_CWD_FEATURE)) {
    throw new Error(
      `The master on this machine (${health.app} ${health.version}) starts sessions only in the project checkout ` +
        `${placement.project.path}, not in ${placement.cwd}. Update kanban-code-server, or launch with --cwd ${placement.project.path}.`
    );
  }
  const created = await client.createTask({
    project: placement.project.path,
    prompt: opts.prompt,
    name: opts.slug,
    assistant: "claude",
    model: opts.model,
    launch: true,
    ...(placement.cwd ? { cwd: placement.cwd } : {}),
  });
  return result("launched", await settled(client, created.id, io));
}

/// The card once its session is named, or as it is after a while: the
/// master launches in the background after answering.
async function settled(client: MasterLaunchClient, cardId: string, io: MasterLaunchIO): Promise<RemoteCard> {
  let card = await client.card(cardId);
  for (let i = 0; i < 40 && !(card.terminals.length > 0 && card.sessionId); i++) {
    await io.sleep(500);
    card = await client.card(cardId);
  }
  return card;
}

function gitRepositoryRoot(dir: string): string | undefined {
  try {
    const common = execFileSync("git", ["-C", dir, "rev-parse", "--path-format=absolute", "--git-common-dir"], {
      encoding: "utf-8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    return common ? dirname(common) : undefined;
  } catch {
    return undefined;
  }
}
