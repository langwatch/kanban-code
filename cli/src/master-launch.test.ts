/**
 * `kanban launch` on a machine whose master is running: the master owns
 * links.json and overwrites it from its own board, so the card and the
 * session come from the master. Also the rush host the CLI starts itself
 * when no master runs: it must be able to run as root, and a message its
 * agent never took must not read as sent.
 */
import { test, describe } from "node:test";
import { strict as assert } from "node:assert";

import {
  agentCard,
  isLoopbackUrl,
  launchThroughMaster,
  localMaster,
  MasterLaunchClient,
  taskPlacement,
} from "./agents/master-launch.js";
import {
  checkRushDelivery,
  rushAgentEnv,
  rushDeliveryProblem,
  RushHostInfo,
  rushFullAccessMode,
  rushStartArgs,
} from "./agents/rush-host.js";
import type { RemoteCard, RemoteTaskRequest } from "./remote-client.js";

function card(over: Partial<RemoteCard> = {}): RemoteCard {
  return {
    id: "card_new",
    title: "survey",
    column: "in_progress",
    assistant: "claude",
    runtime: "rush",
    isLive: true,
    isBusy: true,
    sessionId: "4aa699b1-a2bf-4dd0-ad83-45fb24bd6576",
    terminals: [{ sessionName: "rush-4aa699b1", label: "Claude", isPrimary: true }],
    prs: [],
    queuedPromptCount: 0,
    archived: false,
    updatedAt: "2026-12-04T10:00:00.000Z",
    ...over,
  };
}

/** A master that records what it is asked. */
function fakeMaster(opts: { cards?: RemoteCard[]; features?: string[]; projects?: string[] } = {}) {
  const calls: { op: string; arg?: unknown }[] = [];
  const created = card();
  const client: MasterLaunchClient = {
    health: async () => ({ app: "kanban-code", version: "t", apiVersion: 1, hostName: "box", features: opts.features ?? ["taskCwd"] }),
    board: async () => ({
      cards: [],
      projects: (opts.projects ?? ["/root/Projects/langwatch"]).map((path) => ({ path, name: path.split("/").pop()! })),
      generatedAt: "",
    }),
    searchCards: async (q) => {
      calls.push({ op: "search", arg: q });
      return { cards: opts.cards ?? [] };
    },
    createTask: async (body: RemoteTaskRequest) => {
      calls.push({ op: "task", arg: body });
      return created;
    },
    resume: async (id) => {
      calls.push({ op: "resume", arg: id });
      return created;
    },
    prompt: async (id, body) => {
      calls.push({ op: "prompt", arg: { id, ...body } });
    },
    card: async () => created,
  };
  return { client, calls };
}

const io = (root?: string) => ({ repositoryRoot: () => root, sleep: async () => {} });

describe("kanban launch with a master on this machine", () => {
  test("a new agent in a worktree is a task the master creates and runs in that worktree", async () => {
    const { client, calls } = fakeMaster();
    const wt = "/root/Projects/langwatch/.worktrees/mythos-audit";
    const result = await launchThroughMaster(
      client,
      { slug: "survey", cwd: wt, model: "claude-opus-5-5", prompt: "read the plan", forceFresh: true },
      io("/root/Projects/langwatch")
    );
    const task = calls.find((c) => c.op === "task")?.arg as RemoteTaskRequest;
    assert.deepEqual(task, {
      project: "/root/Projects/langwatch",
      prompt: "read the plan",
      name: "survey",
      assistant: "claude",
      model: "claude-opus-5-5",
      launch: true,
      cwd: wt,
    });
    assert.equal(result.action, "launched");
    assert.equal(result.cardId, "card_new");
    assert.equal(result.tmuxName, "rush-4aa699b1");
  });

  test("the project checkout itself needs no cwd", async () => {
    const { client, calls } = fakeMaster({ features: [] });
    await launchThroughMaster(client, { slug: "survey", cwd: "/root/Projects/langwatch", prompt: "go", forceFresh: false }, io());
    const task = calls.find((c) => c.op === "task")?.arg as RemoteTaskRequest;
    assert.equal(task.cwd, undefined);
    assert.equal(task.project, "/root/Projects/langwatch");
  });

  test("without a first message it fails before creating anything", async () => {
    const { client, calls } = fakeMaster();
    await assert.rejects(
      launchThroughMaster(client, { slug: "survey", cwd: "/root/Projects/langwatch", forceFresh: true }, io()),
      /--prompt/
    );
    assert.equal(calls.filter((c) => c.op === "task").length, 0);
  });

  test("an older master that cannot run in a worktree is refused with what to do", async () => {
    const { client, calls } = fakeMaster({ features: ["images"] });
    await assert.rejects(
      launchThroughMaster(
        client,
        { slug: "survey", cwd: "/root/Projects/langwatch/.worktrees/x", prompt: "go", forceFresh: true },
        io("/root/Projects/langwatch")
      ),
      /Update kanban-code-server/
    );
    assert.equal(calls.filter((c) => c.op === "task").length, 0);
  });

  test("a directory in no known project is refused", async () => {
    const { client } = fakeMaster();
    await assert.rejects(
      launchThroughMaster(client, { slug: "s", cwd: "/tmp/elsewhere", prompt: "go", forceFresh: true }, io()),
      /no project the master/
    );
  });

  test("a live card of the agent is left running and gets the message", async () => {
    const { client, calls } = fakeMaster({ cards: [card({ id: "card_old" })] });
    const result = await launchThroughMaster(
      client,
      { slug: "survey", cwd: "/root/Projects/langwatch", prompt: "next", forceFresh: false },
      io()
    );
    assert.equal(result.action, "noop-running");
    assert.equal(result.cardId, "card_old");
    assert.deepEqual(calls.find((c) => c.op === "prompt")?.arg, { id: "card_old", text: "next", mode: "queue" });
    assert.equal(calls.filter((c) => c.op === "task").length, 0);
  });

  test("a stopped card of the agent is resumed by the master", async () => {
    const { client, calls } = fakeMaster({ cards: [card({ id: "card_old", isLive: false })] });
    const result = await launchThroughMaster(client, { slug: "survey", cwd: "/root/Projects/langwatch", forceFresh: false }, io());
    assert.equal(result.action, "resumed");
    assert.deepEqual(calls.find((c) => c.op === "resume")?.arg, "card_old");
  });

  test("the agent's card is matched by its exact title, live and unarchived first", () => {
    const cards = [
      card({ id: "a", title: "survey-2" }),
      card({ id: "b", isLive: false, lastActivity: "2026-12-04T11:00:00Z" }),
      card({ id: "c", archived: true }),
      card({ id: "d", isLive: true, lastActivity: "2026-12-04T09:00:00Z" }),
    ];
    assert.equal(agentCard(cards, "survey")?.id, "d");
    assert.equal(agentCard(cards, "nope"), undefined);
  });

  test("a worktree outside the project folder is placed by its repository", () => {
    const projects = [{ path: "/r/app", name: "app" }];
    assert.deepEqual(taskPlacement("/r/app", projects, () => undefined), { project: projects[0] });
    assert.deepEqual(taskPlacement("/r/app/sub", projects, () => undefined), { project: projects[0], cwd: "/r/app/sub" });
    assert.deepEqual(taskPlacement("/w/app-x", projects, () => "/r/app"), { project: projects[0], cwd: "/w/app-x" });
    assert.equal(taskPlacement("/w/other", projects, () => "/w/other"), undefined);
  });

  test("the master is reached only on this machine, and only when it runs", () => {
    assert.equal(localMaster({}, () => false, { url: "http://127.0.0.1:7780", token: "t" }), undefined);
    const ok = localMaster({}, () => true, { url: "http://127.0.0.1:7780", token: "t" });
    assert.ok(ok && "client" in ok);
    const remote = localMaster({}, () => true, { url: "http://mac.tail:7780", token: "t" });
    assert.ok(remote && "problem" in remote && /kanban remote login/.test(remote.problem));
    assert.ok(isLoopbackUrl("http://localhost:7780"));
    assert.ok(isLoopbackUrl("http://[::1]:7780"));
    assert.ok(!isLoopbackUrl("http://10.0.0.1:7780"));
  });
});

describe("a rush host the CLI starts itself", () => {
  test("as root it runs Claude as in a sandbox, so skipped permissions are accepted", () => {
    assert.deepEqual(rushAgentEnv({ KANBAN_SLUG: "s" }, 0), { IS_SANDBOX: "1", KANBAN_SLUG: "s" });
    assert.deepEqual(rushAgentEnv({ KANBAN_SLUG: "s" }, 501), { KANBAN_SLUG: "s" });
  });

  test("the agent kind and its full-access mode go to rush", () => {
    const base = { cwd: "/w", sessionId: "s", resume: false, name: "n", env: {}, meta: {} };
    assert.deepEqual(rushStartArgs(base).slice(0, 4), ["session", "start", "--agent", "claude"]);
    const codex = rushStartArgs({ ...base, agent: "codex", permissionMode: rushFullAccessMode("codex") });
    assert.equal(codex[codex.indexOf("--agent") + 1], "codex");
    assert.equal(codex[codex.indexOf("--permission-mode") + 1], "full-access");
    assert.equal(rushFullAccessMode("claude"), "bypassPermissions");
  });

  test("a first message goes in on stdin as the host starts", () => {
    const args = rushStartArgs({ cwd: "/w", sessionId: "s", resume: false, name: "n", env: {}, meta: {}, prompt: "hi" });
    const i = args.indexOf("--prompt-file");
    assert.equal(args[i + 1], "-");
  });
});

describe("a message sent to a rush host", () => {
  const sentAt = Date.parse("2026-12-04T10:20:23Z");
  function staged(hosts: (RushHostInfo | undefined)[]) {
    let t = sentAt;
    let i = 0;
    return {
      info: () => hosts[Math.min(i++, hosts.length - 1)],
      sleep: (ms: number) => {
        t += ms;
      },
      now: () => t,
    };
  }
  const host = (over: Partial<RushHostInfo>): RushHostInfo => ({ id: "4aa699b1", sessionId: "x", ...over });

  test("fails when the agent exited before working on it", () => {
    const io = staged([
      host({ state: "working", turnBegan: "2026-12-04T10:20:23.7Z" }),
      host({
        state: "idle",
        sleeping: true,
        error: "exit status 1: --dangerously-skip-permissions cannot be used with root/sudo privileges",
        updatedAt: "2026-12-04T10:20:25Z",
        turnBegan: "2026-12-04T10:20:23.7Z",
      }),
    ]);
    assert.match(rushDeliveryProblem("4aa699b1", sentAt, { io }) ?? "", /root\/sudo/);
  });

  test("is taken once a turn keeps running, or a reply came", () => {
    const working = staged([host({ state: "working", turnBegan: "2026-12-04T10:20:24Z" })]);
    assert.equal(rushDeliveryProblem("4aa699b1", sentAt, { io: working, timeoutMs: 60_000 }), undefined);
    const busy = staged([host({ state: "working", turnBegan: "2026-12-04T10:19:00Z" })]);
    let polls = 0;
    const counted = { ...busy, info: () => (polls++, busy.info()) };
    assert.equal(rushDeliveryProblem("4aa699b1", sentAt, { io: counted }), undefined);
    assert.equal(polls, 1, "a turn already under way takes the message into rush's queue at once");
    const replied = staged([host({ state: "idle", lastReplyAt: "2026-12-04T10:20:30Z", error: "old", updatedAt: "2026-12-04T10:20:30Z" })]);
    assert.equal(rushDeliveryProblem("4aa699b1", sentAt, { io: replied }), undefined);
  });

  test("an error from before the message is not this message's", () => {
    const io = staged([host({ state: "idle", error: "old failure", updatedAt: "2026-12-04T09:00:00Z" })]);
    assert.equal(rushDeliveryProblem("4aa699b1", sentAt, { io, timeoutMs: 2_000 }), undefined);
  });

  test("kanban send reports the failure for a rush session only", () => {
    const failing = () => "agent exited";
    assert.equal(checkRushDelivery("rush-4aa699b1", { ok: true }, sentAt, failing).ok, false);
    assert.deepEqual(checkRushDelivery("my-tmux", { ok: true }, sentAt, failing), { ok: true });
    assert.deepEqual(checkRushDelivery("rush-4aa699b1", { ok: true }, sentAt, () => undefined), { ok: true });
  });
});
