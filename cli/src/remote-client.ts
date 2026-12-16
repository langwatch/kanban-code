/**
 * `kanban remote`: drive the Kanban Code app on a Mac over its HTTP API
 * (docs/remote-control.md) from any machine on the same tailnet, such as an
 * agent on a Linux VM. The client side imports nothing that needs macOS, so
 * the same build runs on plain node elsewhere.
 *
 * `pair`, `devices` and `revoke` run on the Mac itself and edit
 * `~/.kanban-code/remote/devices.json` (see remote-devices.ts).
 */

import type { Command } from "commander";
import { InvalidArgumentError, Option } from "commander";
import { spawnSync } from "node:child_process";
import { chmodSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, readSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { randomUUID } from "node:crypto";
import { kanbanHome } from "./paths.js";
import {
  REMOTE_DEFAULT_PORT,
  REMOTE_SCOPES,
  addDevice,
  defaultServerUrl,
  listDevices,
  pairingLink,
  remoteDevicesPath,
  revokeDevice,
  type RemoteScope,
} from "./remote-devices.js";

// ── Wire types (Sources/KanbanCodeRemoteKit/RemoteModels.swift) ──────

export type RemoteColumn = "backlog" | "in_progress" | "requires_attention" | "in_review" | "done" | "all_sessions";

export const COLUMN_NAMES: Record<RemoteColumn, string> = {
  backlog: "Backlog",
  in_progress: "In Progress",
  requires_attention: "Waiting",
  in_review: "In Review",
  done: "Done",
  all_sessions: "All Sessions",
};

export interface RemoteHealth {
  app: string;
  version: string;
  apiVersion: number;
  hostName: string;
  /** Features beyond apiVersion 1 ("images", "queue", "terminalScroll"); missing on older servers. */
  features?: string[];
}

export interface RemoteDevice {
  id: string;
  name: string;
  scope: RemoteScope;
  createdAt: string;
  lastSeenAt?: string | null;
}

export interface RemotePR {
  number: number;
  url?: string | null;
  title?: string | null;
  status?: string | null;
}

export interface RemoteTerminal {
  sessionName: string;
  label: string;
  isPrimary: boolean;
}

export interface RemoteCard {
  id: string;
  title: string;
  column: RemoteColumn;
  projectPath?: string | null;
  projectName?: string | null;
  branch?: string | null;
  worktreePath?: string | null;
  assistant: string;
  /** "agtop" is a rush host, under the name rush had before it was renamed. */
  runtime: "tmux" | "agtop" | "rush" | "machine" | "none";
  isLive: boolean;
  isBusy: boolean;
  sessionId?: string | null;
  terminals: RemoteTerminal[];
  prs: RemotePR[];
  queuedPromptCount: number;
  queuedPrompts?: RemoteQueuedPrompt[];
  parentCardId?: string | null;
  archived: boolean;
  lastActivity?: string | null;
  updatedAt: string;
  /** The master that owns the card and runs its session. */
  machineId?: string | null;
  machineName?: string | null;
  /** Its assistant stopped on its plan's usage limit; present while it holds. */
  usageLimit?: RemoteUsageLimit | null;
}

/** A plan usage limit a card's assistant stopped on, as rush reports it. */
export interface RemoteUsageLimit {
  /** "five_hour", "seven_day", ... */
  window: string;
  /** ISO 8601; missing when rush does not say. */
  resetsAt?: string | null;
}

/** Whether the card waits out a usage limit at `now`. */
export function isUsageLimited(card: RemoteCard, now: Date = new Date()): boolean {
  const limit = card.usageLimit;
  if (!limit) return false;
  if (!limit.resetsAt) return true;
  const resets = Date.parse(limit.resetsAt);
  return Number.isNaN(resets) || resets > now.getTime();
}

/** One machine a task can run on (GET /v1/machines). */
export interface RemoteMachineEntry {
  /** Machine id of a master; missing for a plain ssh machine. */
  id?: string | null;
  name: string;
  /** `this` is the master serving the API: tasks run there unless told otherwise. */
  kind: "this" | "master" | "ssh";
  online?: boolean | null;
  alwaysOn?: boolean | null;
}

export interface RemoteQueuedPrompt {
  id: string;
  text: string;
  imageCount?: number;
}

/** An image with a prompt or task: PNG, JPEG, GIF or WebP, base64. */
export interface RemoteImage {
  mediaType: string;
  data: string;
}

export const REMOTE_IMAGE_MAX_BYTES = 5 * 1024 * 1024;
// Matches RemoteImage.maxCount on the server.
export const REMOTE_IMAGE_MAX_COUNT = 40;

/** The media type of image bytes, from their signature. */
export function imageMediaType(bytes: Uint8Array): string | undefined {
  const starts = (sig: number[], at = 0) => sig.every((b, i) => bytes[at + i] === b);
  if (starts([0x89, 0x50, 0x4e, 0x47])) return "image/png";
  if (starts([0xff, 0xd8, 0xff])) return "image/jpeg";
  if (starts([0x47, 0x49, 0x46, 0x38])) return "image/gif";
  if (starts([0x52, 0x49, 0x46, 0x46]) && starts([0x57, 0x45, 0x42, 0x50], 8)) return "image/webp";
  return undefined;
}

/** Reads image files for a prompt or task, checked as the server checks them. */
export function readImages(paths: string[]): RemoteImage[] {
  if (paths.length > REMOTE_IMAGE_MAX_COUNT) {
    throw new RemoteCliError(`At most ${REMOTE_IMAGE_MAX_COUNT} images per prompt, got ${paths.length}.`);
  }
  return paths.map((path) => {
    let bytes: Buffer;
    try {
      bytes = readFileSync(path);
    } catch {
      throw new RemoteCliError(`Cannot read image ${path}.`);
    }
    const mediaType = imageMediaType(bytes);
    if (!mediaType) throw new RemoteCliError(`${path} is not a PNG, JPEG, GIF or WebP image.`);
    if (bytes.length > REMOTE_IMAGE_MAX_BYTES) {
      throw new RemoteCliError(`${path} is ${bytes.length} bytes, over the ${REMOTE_IMAGE_MAX_BYTES} byte limit.`);
    }
    return { mediaType, data: bytes.toString("base64") };
  });
}

/** The largest file attached with --file, as the server takes it. */
export const PROMPT_FILE_MAX_BYTES = 2 * 1024 ** 3;
/** Bytes per upload request. */
export const PROMPT_FILE_CHUNK_BYTES = 8 * 1024 * 1024;

/** The prompt line that points the assistant at a file. */
export function promptFileLine(path: string): string {
  return `[File: ${path}]`;
}

/** `text` with one file line per path after it. */
export function appendPromptFiles(text: string, paths: string[]): string {
  if (!paths.length) return text;
  const lines = paths.map(promptFileLine).join("\n");
  const trimmed = text.trim();
  return trimmed ? `${trimmed}\n\n${lines}` : lines;
}

export interface RemotePromptFile {
  path: string;
  received: number;
  size: number;
}

export interface RemoteProject {
  path: string;
  name: string;
}

export interface RemoteBoard {
  cards: RemoteCard[];
  projects: RemoteProject[];
  generatedAt: string;
}

export interface RemoteMessage {
  id: string;
  role: "user" | "assistant" | "tool" | "system";
  text: string;
  at?: string | null;
  /** The long text behind a system note: the summary of a compaction. */
  detail?: string | null;
}

export interface RemoteTranscript {
  cardId: string;
  messages: RemoteMessage[];
  olderCursor?: string | null;
}

export interface RemoteTaskRequest {
  project: string;
  prompt: string;
  name?: string;
  worktree?: string;
  assistant?: string;
  model?: string;
  launch?: boolean;
  images?: RemoteImage[];
  /** A machine name from GET /v1/machines; omitted, the project default. */
  machine?: string;
  /** "agent" when an agent asks for the card; omitted, the human. */
  origin?: "human" | "agent";
  /** Feature taskCwd: an existing directory inside the project the session runs in. */
  cwd?: string;
  /** "rush" or "tmux"; omitted, the setting of the machine that runs the card. */
  runtime?: "rush" | "tmux";
}

/**
 * Who asks for a task from this CLI: an agent when it runs inside an
 * assistant session (a card's session, Claude Code, Codex), else the human.
 */
export function taskOriginOf(env: NodeJS.ProcessEnv = process.env): "human" | "agent" {
  return env.KANBAN_CARD_ID || env.CLAUDECODE || env.CODEX_THREAD_ID ? "agent" : "human";
}

export interface RemotePromptRequest {
  /** May be empty when images has some. */
  text: string;
  mode?: "queue" | "now";
  images?: RemoteImage[];
  /** The conversation of the card the prompt belongs to, such as swift-otter; absent for Main. */
  conversation?: string;
}

// ── Errors ───────────────────────────────────────────────────────────

/** A failure the CLI reports as one line on stderr, with an exit code. */
export class RemoteCliError extends Error {
  constructor(message: string, readonly exitCode = 1) {
    super(message);
  }
}

export class RemoteHttpError extends RemoteCliError {
  constructor(readonly status: number, readonly serverMessage: string, message: string) {
    super(message, 1);
  }
}

// ── Client configuration ─────────────────────────────────────────────

export interface RemoteClientConfig {
  url: string;
  token: string;
  deviceId?: string;
  deviceName?: string;
  scope?: RemoteScope;
  hostName?: string;
  savedAt?: string;
}

export function remoteClientConfigPath(): string {
  return join(kanbanHome(), "remote-client.json");
}

export function readClientConfig(path = remoteClientConfigPath()): RemoteClientConfig | undefined {
  if (!existsSync(path)) return undefined;
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8")) as RemoteClientConfig;
    return parsed && typeof parsed.url === "string" && typeof parsed.token === "string" ? parsed : undefined;
  } catch {
    return undefined;
  }
}

export function writeClientConfig(config: RemoteClientConfig, path = remoteClientConfigPath()): void {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(config, null, 2) + "\n", { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, path);
}

/** `KANBAN_REMOTE_URL` and `KANBAN_REMOTE_TOKEN` override the saved login, each on its own. */
export function resolveClientConfig(
  env: NodeJS.ProcessEnv = process.env,
  path = remoteClientConfigPath()
): { config: RemoteClientConfig; source: string } {
  const saved = readClientConfig(path);
  const url = env.KANBAN_REMOTE_URL || saved?.url;
  const token = env.KANBAN_REMOTE_TOKEN || saved?.token;
  if (!url || !token) {
    throw new RemoteCliError(
      "Not logged in to a Kanban Code Mac. Run: kanban remote login <url> --token <token>\n" +
        "(or set KANBAN_REMOTE_URL and KANBAN_REMOTE_TOKEN)."
    );
  }
  const fromEnv = [env.KANBAN_REMOTE_URL && "KANBAN_REMOTE_URL", env.KANBAN_REMOTE_TOKEN && "KANBAN_REMOTE_TOKEN"]
    .filter(Boolean)
    .join(", ");
  const source = fromEnv ? (saved ? `${fromEnv} over ${path}` : fromEnv) : path;
  return { config: { ...(saved ?? {}), url: normalizeUrl(url), token }, source };
}

/** Adds `http://` when no scheme is given and drops trailing slashes. */
export function normalizeUrl(raw: string): string {
  let url = raw.trim();
  if (!/^[a-z][a-z0-9+.-]*:\/\//i.test(url)) url = `http://${url}`;
  return url.replace(/\/+$/, "");
}

// ── HTTP client ──────────────────────────────────────────────────────

export type FetchLike = (input: string, init?: RequestInit) => Promise<Response>;

export class RemoteClient {
  constructor(
    readonly baseUrl: string,
    private readonly token: string | undefined,
    private readonly fetchImpl: FetchLike = fetch,
    private readonly timeoutMs = 20_000
  ) {}

  health(): Promise<RemoteHealth> {
    return this.request("GET", "/v1/health", undefined, { auth: false });
  }

  me(): Promise<RemoteDevice> {
    return this.request("GET", "/v1/me");
  }

  /** The working set (no archived, no All Sessions, recent Done), or every card with `all`. */
  board(opts: { all?: boolean } = {}): Promise<RemoteBoard> {
    return this.request("GET", opts.all ? "/v1/board?all=1" : "/v1/board");
  }

  /**
   * Cards matching every word of `query` among all the cards the master and
   * its peers know, archived and All Sessions included. Board cards first,
   * then the most recently active.
   */
  searchCards(query: string, opts: { limit?: number } = {}): Promise<RemoteCardSearchResult> {
    const limit = opts.limit ? `&limit=${opts.limit}` : "";
    return this.request("GET", `/v1/cards/search?q=${encodeURIComponent(query)}${limit}`);
  }

  card(id: string): Promise<RemoteCard> {
    return this.request("GET", `/v1/cards/${encodeURIComponent(id)}`);
  }

  transcript(id: string, opts: { limit?: number; before?: string } = {}): Promise<RemoteTranscript> {
    const q = new URLSearchParams();
    if (opts.limit !== undefined) q.set("limit", String(opts.limit));
    if (opts.before) q.set("before", opts.before);
    const suffix = q.size ? `?${q.toString()}` : "";
    return this.request("GET", `/v1/cards/${encodeURIComponent(id)}/transcript${suffix}`);
  }

  /** Undefined when the server predates machine choice. */
  async machines(): Promise<RemoteMachineEntry[] | undefined> {
    try {
      return (await this.request<{ machines: RemoteMachineEntry[] }>("GET", "/v1/machines")).machines;
    } catch (error) {
      if (error instanceof RemoteHttpError && error.status === 404) return undefined;
      throw error;
    }
  }

  createTask(body: RemoteTaskRequest): Promise<RemoteCard> {
    return this.request("POST", "/v1/tasks", body);
  }

  async prompt(id: string, body: RemotePromptRequest): Promise<void> {
    await this.request("POST", `/v1/cards/${encodeURIComponent(id)}/prompt`, body);
  }

  /**
   * Uploads a file for the card's prompt, a chunk at a time read from disk,
   * to the master that owns the card. Returns its path on the machine where
   * the card's assistant runs.
   */
  async uploadPromptFile(id: string, filePath: string): Promise<string> {
    let size: number;
    try {
      size = statSync(filePath).size;
    } catch {
      throw new RemoteCliError(`Cannot read file ${filePath}.`);
    }
    if (size > PROMPT_FILE_MAX_BYTES) {
      throw new RemoteCliError(`${filePath} is ${size} bytes, over the ${PROMPT_FILE_MAX_BYTES} byte limit for attachments.`);
    }
    const name = basename(filePath);
    const upload = randomUUID();
    const fd = openSync(filePath, "r");
    try {
      const buffer = Buffer.alloc(Math.min(PROMPT_FILE_CHUNK_BYTES, Math.max(size, 1)));
      let offset = 0;
      for (;;) {
        const read = readSync(fd, buffer, 0, buffer.length, offset);
        // Percent-encoded, not form-encoded: the server reads "+" as a plus.
        const query = [`upload=${upload}`, `name=${encodeURIComponent(name)}`, `size=${size}`, `offset=${offset}`].join("&");
        const answer = await this.requestBytes<RemotePromptFile>(
          "POST",
          `/v1/cards/${encodeURIComponent(id)}/files?${query}`,
          buffer.subarray(0, read)
        );
        offset += read;
        if (answer.received >= answer.size) return answer.path;
        if (read === 0) throw new RemoteCliError(`${filePath} ended at byte ${offset}, short of ${size}.`);
      }
    } finally {
      closeSync(fd);
    }
  }

  async interrupt(id: string): Promise<void> {
    await this.request("POST", `/v1/cards/${encodeURIComponent(id)}/interrupt`, {});
  }

  resume(id: string): Promise<RemoteCard> {
    return this.request("POST", `/v1/cards/${encodeURIComponent(id)}/resume`, {});
  }

  /** A request whose body is raw bytes, with a long timeout. */
  private requestBytes<T>(method: string, path: string, bytes: Uint8Array): Promise<T> {
    return this.request<T>(method, path, bytes, {}, 600_000);
  }

  private async request<T>(
    method: string,
    path: string,
    body?: unknown,
    opts: { auth?: boolean } = {},
    timeoutMs = this.timeoutMs
  ): Promise<T> {
    const headers: Record<string, string> = { accept: "application/json" };
    if (opts.auth !== false && this.token) headers.authorization = `Bearer ${this.token}`;
    const isBytes = body instanceof Uint8Array;
    if (body !== undefined) headers["content-type"] = isBytes ? "application/octet-stream" : "application/json";
    let res: Response;
    try {
      res = await this.fetchImpl(this.baseUrl + path, {
        method,
        headers,
        body: body === undefined ? undefined : isBytes ? (body as unknown as BodyInit) : JSON.stringify(body),
        signal: AbortSignal.timeout(timeoutMs),
      });
    } catch (error) {
      throw new RemoteCliError(unreachableMessage(this.baseUrl, error));
    }
    const text = await res.text();
    if (!res.ok) {
      let serverMessage = text.trim();
      try {
        const parsed = JSON.parse(text) as { error?: string };
        if (parsed && typeof parsed.error === "string") serverMessage = parsed.error;
      } catch {
        // Not JSON: keep the raw body.
      }
      throw new RemoteHttpError(res.status, serverMessage, httpErrorMessage(res.status, serverMessage, method, path));
    }
    if (!text) return undefined as T;
    try {
      return JSON.parse(text) as T;
    } catch {
      throw new RemoteCliError(`${method} ${path}: the server answered ${res.status} with a body that is not JSON.`);
    }
  }
}

function unreachableMessage(baseUrl: string, error: unknown): string {
  const err = error as { name?: string; message?: string; cause?: { code?: string; message?: string } };
  const reason =
    err?.name === "TimeoutError" || err?.name === "AbortError"
      ? "timed out"
      : err?.cause?.code ?? err?.cause?.message ?? err?.message ?? String(error);
  return (
    `Cannot reach Kanban Code at ${baseUrl} (${reason}).\n` +
    "Check that the master answers: on a Mac, Kanban Code open with Settings > Remote Control on; on a box, " +
    "`systemctl status kanban-code-server`. A remote master must be on the same Tailscale tailnet (`tailscale status`)."
  );
}

function httpErrorMessage(status: number, serverMessage: string, method: string, path: string): string {
  const detail = serverMessage ? `: ${serverMessage}` : "";
  switch (status) {
    case 401:
      return (
        `The Mac refused the token (401${detail}). ` +
        "Pair again on the Mac with `kanban remote pair --name <device>` and run `kanban remote login`."
      );
    case 403:
      return `This device's scope does not allow ${method} ${path} (403${detail}).`;
    case 404:
      return `Not found (404${detail}).`;
    case 409:
      return `Conflict (409${detail}).`;
    default:
      return `${method} ${path} failed with ${status}${detail}.`;
  }
}

// ── Machines ─────────────────────────────────────────────────────────

const THIS_MACHINE_ALIASES = new Set(["this", "here", "local"]);

/**
 * The machine `ref` names: `this`, `here` or `local` for the master the CLI
 * talks to, a name or machine id (any case), or `mac` for the one master
 * that is not an always-on server.
 */
export function resolveMachine(machines: RemoteMachineEntry[], ref: string): RemoteMachineEntry {
  const wanted = ref.trim().toLowerCase();
  const self = machines.find((m) => m.kind === "this");
  if (THIS_MACHINE_ALIASES.has(wanted) && self) return self;
  const named = machines.find((m) => m.name.toLowerCase() === wanted || m.id?.toLowerCase() === wanted);
  if (named) return named;
  if (wanted === "mac") {
    const macs = machines.filter((m) => m.kind !== "ssh" && m.alwaysOn !== true);
    if (macs.length === 1) return macs[0];
  }
  const known = machines.map((m) => m.name).join(", ") || "none";
  throw new RemoteCliError(`No machine '${ref}'. Machines: ${known} (see kanban remote machines).`);
}

export function formatMachines(machines: RemoteMachineEntry[]): string {
  if (machines.length === 0) return "No machines.";
  return machines
    .map((m) => {
      const kind = m.kind === "this" ? "this master (default)" : m.kind === "master" ? "master" : "ssh machine";
      const state = m.online === true ? "online" : m.online === false ? "offline" : "-";
      return `${pad(m.name, 28)} ${pad(kind, 22)} ${state}`;
    })
    .join("\n");
}

// ── Card lookup ──────────────────────────────────────────────────────

/** Exact id, then a unique id prefix, then an exact title (case-sensitive, then not). */
export function resolveCardRef(cards: RemoteCard[], ref: string): RemoteCard {
  const wanted = ref.trim();
  if (!wanted) throw new RemoteCliError("Give a card id, id prefix or title.");
  const exact = cards.find((c) => c.id === wanted);
  if (exact) return exact;

  const byPrefix = cards.filter((c) => c.id.startsWith(wanted));
  if (byPrefix.length === 1) return byPrefix[0];
  if (byPrefix.length > 1) throw ambiguous(ref, byPrefix);

  for (const match of [
    (c: RemoteCard) => c.title === wanted,
    (c: RemoteCard) => c.title.toLowerCase() === wanted.toLowerCase(),
  ]) {
    const byTitle = cards.filter(match);
    if (byTitle.length === 1) return byTitle[0];
    if (byTitle.length > 1) throw ambiguous(ref, byTitle);
  }
  throw new RemoteCliError(`No card matches '${ref}'. See kanban remote cards.`);
}

function ambiguous(ref: string, cards: RemoteCard[]): RemoteCliError {
  const lines = cards.slice(0, 10).map((c) => `  ${c.id}  ${c.title}`);
  return new RemoteCliError(`'${ref}' matches ${cards.length} cards, use a longer id:\n${lines.join("\n")}`);
}

/** Accepts the wire value (`requires_attention`) or the display name (`Waiting`, `in progress`). */
export function parseColumn(raw: string): RemoteColumn {
  const key = raw.trim().toLowerCase().replace(/[\s-]+/g, "_");
  for (const [wire, display] of Object.entries(COLUMN_NAMES)) {
    if (wire === key || display.toLowerCase().replace(/\s+/g, "_") === key) return wire as RemoteColumn;
  }
  const known = Object.entries(COLUMN_NAMES)
    .map(([wire, display]) => `${wire} (${display})`)
    .join(", ");
  throw new RemoteCliError(`Unknown column '${raw}'. Known: ${known}.`);
}

export interface RemoteCardSearchResult {
  cards: RemoteCard[];
  /** More cards matched than the limit let through. */
  truncated?: boolean;
  /** Peer masters that did not answer in time. */
  unreachable?: string[];
}

export function filterCards(
  cards: RemoteCard[],
  opts: { column?: string; project?: string; all?: boolean }
): RemoteCard[] {
  let out = opts.all ? cards : cards.filter((c) => !c.archived);
  if (opts.column) {
    const column = parseColumn(opts.column);
    out = out.filter((c) => c.column === column);
  }
  if (opts.project) {
    const p = opts.project.trim().toLowerCase();
    out = out.filter(
      (c) => c.projectName?.toLowerCase() === p || c.projectPath?.toLowerCase() === p || c.projectPath?.toLowerCase() === p.replace(/\/+$/, "")
    );
  }
  return out;
}

// ── Formatting ───────────────────────────────────────────────────────

export function cardState(card: RemoteCard, now: Date = new Date()): string {
  if (isUsageLimited(card, now)) return "limited";
  if (card.isBusy) return "busy";
  if (card.isLive) return "idle";
  return "stopped";
}

/** What `send` adds after "Queued for <card>": when the message gets read. */
export function queuedNote(card: RemoteCard, now: Date = new Date()): string {
  if (isUsageLimited(card, now)) {
    const resets = card.usageLimit?.resetsAt;
    return resets
      ? `, but its agent is paused on its usage limit until ${new Date(resets).toLocaleString()}`
      : ", but its agent is paused on its usage limit";
  }
  return card.isBusy ? ", delivered when the turn ends" : "";
}

export function formatCardLine(card: RemoteCard, idWidth = card.id.length): string {
  const project = card.projectName ?? "-";
  const queued = card.queuedPromptCount > 0 ? ` +${card.queuedPromptCount}q` : "";
  return `${pad(card.id, idWidth)}  ${pad(COLUMN_NAMES[card.column] ?? card.column, 12)} ${pad(cardState(card) + queued, 11)} ${pad(project, 16)} ${card.title}`;
}

export function formatCardsTable(cards: RemoteCard[]): string {
  if (cards.length === 0) return "No cards.";
  const order = Object.keys(COLUMN_NAMES) as RemoteColumn[];
  const sorted = [...cards].sort(
    (a, b) =>
      order.indexOf(a.column) - order.indexOf(b.column) ||
      (b.lastActivity ?? b.updatedAt).localeCompare(a.lastActivity ?? a.updatedAt)
  );
  const idWidth = Math.max(...sorted.map((c) => c.id.length));
  return sorted.map((c) => formatCardLine(c, idWidth)).join("\n");
}

export function formatCardDetail(card: RemoteCard): string {
  const lines = [
    `${card.title}`,
    `  id:         ${card.id}`,
    `  column:     ${COLUMN_NAMES[card.column] ?? card.column}`,
    `  state:      ${cardState(card)}${card.queuedPromptCount ? ` (${card.queuedPromptCount} queued prompts)` : ""}`,
    `  project:    ${card.projectName ?? "-"}${card.projectPath ? ` (${card.projectPath})` : ""}`,
    `  assistant:  ${card.assistant} on ${card.runtime === "agtop" ? "rush" : card.runtime}`,
  ];
  if (card.machineName) lines.push(`  machine:    ${card.machineName}`);
  if (card.branch) lines.push(`  branch:     ${card.branch}`);
  if (card.worktreePath) lines.push(`  worktree:   ${card.worktreePath}`);
  if (card.sessionId) lines.push(`  session:    ${card.sessionId}`);
  for (const pr of card.prs ?? []) {
    lines.push(`  pr:         #${pr.number}${pr.status ? ` ${pr.status}` : ""}${pr.title ? ` ${pr.title}` : ""}${pr.url ? ` ${pr.url}` : ""}`);
  }
  if (card.parentCardId) lines.push(`  parent:     ${card.parentCardId}`);
  if (card.archived) lines.push(`  archived:   yes`);
  if (card.lastActivity) lines.push(`  activity:   ${card.lastActivity}`);
  return lines.join("\n");
}

export function formatMessage(message: RemoteMessage): string {
  const time = message.at ? message.at.slice(11, 19) + " " : "";
  if (message.role === "tool") return `${time}[tool] ${message.text}`;
  return `${time}${message.role}:\n${indent(message.text)}\n`;
}

function indent(text: string): string {
  return text
    .split("\n")
    .map((line) => (line ? `  ${line}` : line))
    .join("\n");
}

function pad(text: string, width: number): string {
  return text.length >= width ? text : text + " ".repeat(width - text.length);
}

// ── Waiting on a card ────────────────────────────────────────────────

export interface WaitOptions {
  intervalMs: number;
  timeoutMs?: number;
  /**
   * A card that has not been seen busy yet counts as finished only after this
   * long, so a task that is still launching is not reported done at once.
   */
  startGraceMs: number;
}

/** A card is settled when it is not in a turn and has no queued prompts. */
export function cardSettled(card: RemoteCard): boolean {
  return !card.isBusy && (card.queuedPromptCount ?? 0) === 0;
}

// ── Command wiring ───────────────────────────────────────────────────

export interface RemoteIO {
  out(text: string): void;
  err(text: string): void;
  readStdin(): Promise<string>;
  env: NodeJS.ProcessEnv;
  sleep(ms: number): Promise<void>;
  now(): number;
  fetch?: FetchLike;
  /** Ends the command with this exit code. */
  exit(code: number): void;
}

export function defaultRemoteIO(): RemoteIO {
  return {
    out: (text) => process.stdout.write(text),
    err: (text) => process.stderr.write(text),
    readStdin: async () => {
      const chunks: Buffer[] = [];
      for await (const chunk of process.stdin) chunks.push(Buffer.from(chunk));
      return Buffer.concat(chunks).toString("utf8");
    },
    env: process.env,
    sleep: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
    now: () => Date.now(),
    exit: (code) => process.exit(code),
  };
}

function collectImage(path: string, previous: string[]): string[] {
  return [...previous, path];
}

function parsePositiveInt(name: string) {
  return (raw: string): number => {
    const n = Number(raw);
    if (!Number.isInteger(n) || n <= 0) throw new InvalidArgumentError(`${name} must be a positive integer.`);
    return n;
  };
}

/** `90`, `90s`, `15m`, `2h` to milliseconds. A bare number is seconds. */
export function parseTimeout(raw: string): number {
  const m = /^(\d+(?:\.\d+)?)\s*(ms|s|m|h)?$/.exec(raw.trim());
  if (!m || Number(m[1]) <= 0) throw new InvalidArgumentError(`Use a duration like 90, 90s, 15m or 2h.`);
  const n = Number(m[1]);
  const unit = m[2] ?? "s";
  return Math.round(n * { ms: 1, s: 1000, m: 60_000, h: 3_600_000 }[unit]!);
}

export function registerRemoteCommands(program: Command, io: RemoteIO = defaultRemoteIO()): Command {
  const remote = program
    .command("remote")
    .description("Drive Kanban Code on a Mac over its remote API (from a phone's tailnet, another machine or an agent)");

  const println = (text: string) => io.out(text.endsWith("\n") ? text : text + "\n");
  const printJson = (data: unknown) => io.out(JSON.stringify(data, null, 2) + "\n");

  /** Runs an action, turning a RemoteCliError into a message on stderr and an exit code. */
  const run =
    <A extends unknown[]>(fn: (...args: A) => Promise<void>) =>
    async (...args: A): Promise<void> => {
      try {
        await fn(...args);
      } catch (error) {
        if (error instanceof RemoteCliError) {
          io.err(`Error: ${error.message}\n`);
          io.exit(error.exitCode);
          return;
        }
        if (error instanceof SyntaxError || (error as NodeJS.ErrnoException)?.code) {
          io.err(`Error: ${(error as Error).message}\n`);
          io.exit(1);
          return;
        }
        throw error;
      }
    };

  const client = (): RemoteClient => {
    const { config } = resolveClientConfig(io.env);
    return new RemoteClient(config.url, config.token, io.fetch);
  };

  const readText = async (parts: string[], what: string): Promise<string> => {
    const text = parts.length === 1 && parts[0] === "-" ? await io.readStdin() : parts.join(" ");
    if (!text.trim()) throw new RemoteCliError(`Give the ${what} as arguments, or '-' to read it from stdin.`);
    return text.replace(/\n+$/, "");
  };

  const findCard = async (c: RemoteClient, ref: string): Promise<RemoteCard> => {
    try {
      return await c.card(ref);
    } catch (error) {
      if (!(error instanceof RemoteHttpError) || (error.status !== 404 && error.status !== 400)) throw error;
    }
    const board = await c.board({ all: true });
    return resolveCardRef(board.cards, ref);
  };

  const withConflictHint = async <T>(ref: string, fn: () => Promise<T>): Promise<T> => {
    try {
      return await fn();
    } catch (error) {
      if (error instanceof RemoteHttpError && error.status === 409) {
        throw new RemoteCliError(
          `${error.serverMessage || "The card has no live session"} (409). Run: kanban remote resume ${ref}`
        );
      }
      throw error;
    }
  };

  // ── login / logout / whoami ──

  remote
    .command("login <url>")
    .description("Check a Mac's remote API and save it with a token in ~/.kanban-code/remote-client.json")
    .requiredOption("--token <token>", "device token printed by `kanban remote pair` or Settings > Remote Control")
    .option("--json", "output as JSON")
    .action(
      run(async (rawUrl: string, opts: { token: string; json?: boolean }) => {
        const url = normalizeUrl(rawUrl);
        const c = new RemoteClient(url, opts.token, io.fetch);
        const health = await c.health();
        if (health.app !== "kanban-code") {
          throw new RemoteCliError(`${url} answered /v1/health but is not Kanban Code (app: ${health.app}).`);
        }
        const me = await c.me();
        const config: RemoteClientConfig = {
          url,
          token: opts.token,
          deviceId: me.id,
          deviceName: me.name,
          scope: me.scope,
          hostName: health.hostName,
          savedAt: new Date(io.now()).toISOString(),
        };
        const path = remoteClientConfigPath();
        writeClientConfig(config, path);
        if (opts.json) return printJson({ url, health, device: me, path });
        println(
          `Logged in to ${health.hostName} (Kanban Code ${health.version}) at ${url} as '${me.name}', scope ${me.scope}.\n` +
            `Saved to ${path}.`
        );
      })
    );

  remote
    .command("logout")
    .description("Forget the saved Mac and token")
    .action(
      run(async () => {
        const path = remoteClientConfigPath();
        if (!existsSync(path)) return println("Not logged in.");
        rmSync(path, { force: true });
        println(`Removed ${path}.`);
      })
    );

  remote
    .command("whoami")
    .description("Show which Mac and device this CLI talks to")
    .option("--json", "output as JSON")
    .action(
      run(async (opts: { json?: boolean }) => {
        const { config, source } = resolveClientConfig(io.env);
        const c = new RemoteClient(config.url, config.token, io.fetch);
        const [health, me] = await Promise.all([c.health(), c.me()]);
        if (opts.json) return printJson({ url: config.url, source, health, device: me });
        println(
          `${me.name} (${me.id}), scope ${me.scope}\n` +
            `Master: ${health.hostName} at ${config.url}, Kanban Code ${health.version}, API v${health.apiVersion}\n` +
            `From: ${source}`
        );
      })
    );

  // ── board ──

  remote
    .command("cards")
    .description("List the Mac's working cards (archived, All Sessions and older Done cards only with --all)")
    .option("--column <column>", "backlog, in_progress, waiting (requires_attention), in_review, done")
    .option("--project <project>", "project name or path")
    .option("--all", "include archived, All Sessions and older Done cards")
    .option("--search <text>", "cards matching every word, among all cards of every master (archived and All Sessions too)")
    .option("--limit <n>", "with --search: how many cards at most (default 50, up to 200)", (v) => parseInt(v, 10))
    .option("--json", "output as JSON")
    .action(
      run(async (opts: { column?: string; project?: string; all?: boolean; search?: string; limit?: number; json?: boolean }) => {
        if (opts.search !== undefined) {
          const result = await client().searchCards(opts.search, { limit: opts.limit });
          const cards = filterCards(result.cards, { ...opts, all: true });
          if (opts.json) return printJson(cards);
          println(cards.length === 0 ? "No cards match." : formatCardsTable(cards));
          if (result.truncated) io.err("More cards match; narrow the search or raise --limit.\n");
          if (result.unreachable?.length) io.err(`No answer from: ${result.unreachable.join(", ")}.\n`);
          return;
        }
        const board = await client().board({ all: opts.all });
        const cards = filterCards(board.cards, opts);
        if (opts.json) return printJson(cards);
        println(formatCardsTable(cards));
      })
    );

  remote
    .command("projects")
    .description("List the Mac's projects, the names `task --project` accepts")
    .option("--json", "output as JSON")
    .action(
      run(async (opts: { json?: boolean }) => {
        const board = await client().board();
        if (opts.json) return printJson(board.projects);
        if (board.projects.length === 0) return println("No projects.");
        println(board.projects.map((p) => `${pad(p.name, 24)} ${p.path}`).join("\n"));
      })
    );

  remote
    .command("machines")
    .description("List the machines a task can run on; tasks run on this master unless task --machine names another")
    .option("--json", "output as JSON")
    .action(
      run(async (opts: { json?: boolean }) => {
        const c = client();
        const machines = await c.machines();
        if (!machines) throw new RemoteCliError(`${c.baseUrl} predates machine choice; update Kanban Code there.`);
        if (opts.json) return printJson(machines);
        println(formatMachines(machines));
      })
    );

  remote
    .command("show <card>")
    .description("Show one card (id, unique id prefix or exact title)")
    .option("--json", "output as JSON")
    .action(
      run(async (ref: string, opts: { json?: boolean }) => {
        const card = await findCard(client(), ref);
        if (opts.json) return printJson(card);
        println(formatCardDetail(card));
      })
    );

  // ── tasks and prompts ──

  remote
    .command("task <prompt...>")
    .description(
      "Create a card in a project and launch it with the prompt ('-' reads the prompt from stdin). " +
        "It runs on the master this CLI is logged into unless --machine names another (see kanban remote machines)"
    )
    .requiredOption("--project <project>", "project name or path on the logged-in master (see kanban remote projects)")
    .option("--worktree [name]", "run in a new git worktree, with this name or a random one")
    .option("--name <name>", "card title")
    .option("--assistant <assistant>", "claude, codex or gemini (default: the project's)")
    .option("--model <model>", "model for the assistant")
    .option(
      "--machine <machine>",
      "machine that runs the card, a name from kanban remote machines, or mac (default: the master this CLI is logged into)"
    )
    .option("--no-launch", "only create the card in the backlog, on the master this CLI is logged into")
    .option(
      "--runtime <runtime>",
      "run the card's sessions in rush or tmux (default: the setting of the machine that runs it; Claude Code and Codex only)"
    )
    .option("--image <path>", "attach an image (PNG, JPEG, GIF or WebP; repeat for more)", collectImage, [] as string[])
    .option(
      "--origin <origin>",
      "who asks for the card, human or agent (default: agent inside an assistant session, else human)"
    )
    .option("--json", "output as JSON")
    .action(
      run(
        async (
          parts: string[],
          opts: {
            origin?: string;
            project: string;
            machine?: string;
            worktree?: string | boolean;
            name?: string;
            assistant?: string;
            model?: string;
            launch: boolean;
            runtime?: string;
            image: string[];
            json?: boolean;
          }
        ) => {
          if (opts.runtime !== undefined && opts.runtime !== "rush" && opts.runtime !== "tmux") {
            throw new RemoteCliError("--runtime must be rush or tmux");
          }
          const prompt = await readText(parts, "prompt");
          const body: RemoteTaskRequest = { project: opts.project, prompt };
          if (opts.origin !== undefined && opts.origin !== "human" && opts.origin !== "agent") {
            throw new RemoteCliError("--origin must be human or agent");
          }
          const origin = (opts.origin as "human" | "agent" | undefined) ?? taskOriginOf(io.env);
          if (origin === "agent") body.origin = "agent";
          if (opts.image.length) body.images = readImages(opts.image);
          if (opts.name) body.name = opts.name;
          if (opts.worktree !== undefined) body.worktree = opts.worktree === true ? "" : String(opts.worktree);
          if (opts.assistant) body.assistant = opts.assistant;
          if (opts.model) body.model = opts.model;
          if (opts.launch === false) body.launch = false;
          if (opts.runtime) body.runtime = opts.runtime as "rush" | "tmux";
          const c = client();
          const machines = await c.machines();
          if (!machines && opts.machine) {
            throw new RemoteCliError(`${c.baseUrl} predates --machine; update Kanban Code there.`);
          }
          const target = machines
            ? opts.machine
              ? resolveMachine(machines, opts.machine)
              : machines.find((m) => m.kind === "this")
            : undefined;
          if (target && target.kind !== "this" && opts.launch === false) {
            throw new RemoteCliError("A --no-launch card stays on the master this CLI is logged into; drop --machine or launch it.");
          }
          if (target) body.machine = target.name;
          const created = await c.createTask(body);
          const card = target ? { ...created, machineId: target.id ?? created.machineId, machineName: target.name } : created;
          if (opts.json) return printJson(card);
          const where = card.machineName ? ` on ${card.machineName}` : "";
          println(
            `Created ${card.id} "${card.title}" in ${card.projectName ?? opts.project}${where} (${COLUMN_NAMES[card.column] ?? card.column}).\n` +
              (opts.launch === false
                ? `Launch it later with: kanban remote resume ${card.id}`
                : `Follow it with: kanban remote transcript ${card.id} --follow`)
          );
        }
      )
    );

  remote
    .command("send <card> [text...]")
    .description("Send a prompt to a card, delivered when its turn ends ('-' reads the text from stdin)")
    .option("--now", "interrupt the current turn and send at once")
    .option("--conversation <id>", "send into one of the card's conversations, such as swift-otter, instead of Main")
    .option("--image <path>", "attach an image (PNG, JPEG, GIF or WebP; repeat for more)", collectImage, [] as string[])
    .option(
      "--file <path>",
      "attach any file (a video, a PDF, a zip; at most 2 GB): it is copied to the machine of the card's assistant and the prompt names its path there (repeat for more)",
      collectImage,
      [] as string[]
    )
    .option("--json", "output as JSON")
    .action(
      run(async (ref: string, parts: string[], opts: { now?: boolean; conversation?: string; image: string[]; file: string[]; json?: boolean }) => {
        const images = readImages(opts.image);
        const attachesOnly = (images.length > 0 || opts.file.length > 0) && parts.length === 0;
        let text = attachesOnly ? "" : await readText(parts, "text");
        const c = client();
        const card = await findCard(c, ref);
        const filePaths: string[] = [];
        for (const file of opts.file) filePaths.push(await c.uploadPromptFile(card.id, file));
        text = appendPromptFiles(text, filePaths);
        const mode = opts.now ? "now" : "queue";
        const body: RemotePromptRequest = { text, mode };
        if (images.length) body.images = images;
        if (opts.conversation) body.conversation = opts.conversation;
        await withConflictHint(card.id, () => c.prompt(card.id, body));
        if (opts.json) return printJson({ ok: true, cardId: card.id, mode });
        println(
          opts.now
            ? `Sent to ${card.id} "${card.title}".`
            : `Queued for ${card.id} "${card.title}"${queuedNote(card)}.`
        );
      })
    );

  remote
    .command("interrupt <card>")
    .description("Interrupt a card's current turn")
    .option("--json", "output as JSON")
    .action(
      run(async (ref: string, opts: { json?: boolean }) => {
        const c = client();
        const card = await findCard(c, ref);
        await withConflictHint(card.id, () => c.interrupt(card.id));
        if (opts.json) return printJson({ ok: true, cardId: card.id });
        println(`Interrupted ${card.id} "${card.title}".`);
      })
    );

  remote
    .command("resume <card>")
    .description("Start or resume a card's session on the Mac")
    .option("--json", "output as JSON")
    .action(
      run(async (ref: string, opts: { json?: boolean }) => {
        const c = client();
        const card = await findCard(c, ref);
        const resumed = await c.resume(card.id);
        if (opts.json) return printJson(resumed);
        println(`Resumed ${resumed.id} "${resumed.title}" (${cardState(resumed)}).`);
      })
    );

  // ── transcript / wait ──

  remote
    .command("transcript <card>")
    .description("Print a card's conversation, oldest first")
    .option("--limit <n>", "number of latest messages", parsePositiveInt("--limit"), 20)
    .option("--follow", "keep printing new messages until the card is idle again")
    .addOption(new Option("--interval <seconds>", "poll interval with --follow").argParser(parsePositiveInt("--interval")).default(3))
    .option("--timeout <duration>", "stop following after this long (90s, 15m, 2h)", parseTimeout)
    .option("--json", "output as JSON (one message per line with --follow)")
    .action(
      run(
        async (
          ref: string,
          opts: { limit: number; follow?: boolean; interval: number; timeout?: number; json?: boolean }
        ) => {
          const c = client();
          const card = await findCard(c, ref);
          const first = await c.transcript(card.id, { limit: opts.limit });
          if (!opts.follow) {
            if (opts.json) return printJson(first);
            if (first.messages.length === 0) return println("No messages yet.");
            return println(first.messages.map(formatMessage).join("\n"));
          }
          const seen = new Set<string>();
          const emit = (messages: RemoteMessage[]) => {
            for (const m of messages) {
              if (seen.has(m.id)) continue;
              seen.add(m.id);
              if (opts.json) io.out(JSON.stringify(m) + "\n");
              else println(formatMessage(m));
            }
          };
          emit(first.messages);
          const outcome = await waitForCard(c, card.id, io, {
            intervalMs: opts.interval * 1000,
            timeoutMs: opts.timeout,
            startGraceMs: 15_000,
            onPoll: async () => emit((await c.transcript(card.id, { limit: 200 })).messages),
          });
          if (outcome.timedOut) throw new RemoteCliError(`Still busy after the timeout.`, 124);
          if (!opts.json) io.err(`${card.id} is ${cardState(outcome.card)}.\n`);
        }
      )
    );

  remote
    .command("wait <card>")
    .description("Block until the card is idle (not in a turn, nothing queued); exit 124 on timeout")
    .option("--timeout <duration>", "give up after this long (90s, 15m, 2h)", parseTimeout)
    .addOption(new Option("--interval <seconds>", "poll interval").argParser(parsePositiveInt("--interval")).default(3))
    .option("--json", "print the final card as JSON")
    .action(
      run(async (ref: string, opts: { timeout?: number; interval: number; json?: boolean }) => {
        const c = client();
        const card = await findCard(c, ref);
        const outcome = await waitForCard(c, card.id, io, {
          intervalMs: opts.interval * 1000,
          timeoutMs: opts.timeout,
          startGraceMs: 15_000,
        });
        if (opts.json) printJson(outcome.card);
        if (outcome.timedOut) throw new RemoteCliError(`${card.id} is still busy after the timeout.`, 124);
        if (!opts.json) println(`${outcome.card.id} "${outcome.card.title}" is ${cardState(outcome.card)}.`);
      })
    );

  // ── terminal ──

  remote
    .command("attach <card>")
    .description("Show one of the card's terminals here, live (the Mac or box that runs it keeps the session)")
    .option("--session <name>", "terminal session name (default: the card's primary terminal)")
    .action(
      run(async (ref: string, opts: { session?: string }) => {
        const { config } = resolveClientConfig(io.env);
        const c = new RemoteClient(config.url, config.token, io.fetch);
        const card = await findCard(c, ref);
        const code = await attachTerminal(terminalSocketUrl(config.url, config.token, card.id, opts.session));
        io.exit(code);
      })
    );

  // ── pairing, on the Mac ──

  remote
    .command("pair")
    .description("On the Mac: add a device and print its token and pairing link")
    .requiredOption("--name <name>", "device name, e.g. iPhone or openclaw")
    .addOption(new Option("--scope <scope>", "full (phone) or agent").choices([...REMOTE_SCOPES]).default("full"))
    .option("--url <url>", `server URL in the link (default: the Mac's Tailscale name, port ${REMOTE_DEFAULT_PORT})`)
    .option("--json", "output as JSON")
    .action(
      run(async (opts: { name: string; scope: RemoteScope; url?: string; json?: boolean }) => {
        const path = remoteDevicesPath();
        const { device, token } = addDevice(opts.name, opts.scope, path);
        const url = opts.url ? normalizeUrl(opts.url) : defaultServerUrl();
        const link = pairingLink(url, token);
        if (opts.json) return printJson({ device, token, url, link, path });
        println(
          `Paired '${device.name}' (${device.id}), scope ${device.scope}.\n\n` +
            `Token (shown once): ${token}\n` +
            `Link: ${link}\n\n` +
            `On the other machine: kanban remote login ${url} --token ${token}\n` +
            `The Mac app answers only with Settings > Remote Control on.`
        );
      })
    );

  remote
    .command("devices")
    .description("On the Mac: list paired devices")
    .option("--json", "output as JSON")
    .action(
      run(async (opts: { json?: boolean }) => {
        const devices = listDevices(remoteDevicesPath()).map(({ tokenHash: _hash, ...rest }) => rest);
        if (opts.json) return printJson(devices);
        if (devices.length === 0) return println("No paired devices.");
        println(
          devices
            .map((d) => `${d.id}  ${pad(String(d.name), 20)} ${pad(String(d.scope), 6)} created ${d.createdAt}  last seen ${d.lastSeenAt ?? "never"}`)
            .join("\n")
        );
      })
    );

  remote
    .command("revoke <device>")
    .description("On the Mac: remove a paired device by id or name; its next request is refused")
    .option("--json", "output as JSON")
    .action(
      run(async (idOrName: string, opts: { json?: boolean }) => {
        let removed;
        try {
          removed = revokeDevice(idOrName, remoteDevicesPath());
        } catch (error) {
          throw new RemoteCliError((error as Error).message);
        }
        const { tokenHash: _hash, ...rest } = removed;
        if (opts.json) return printJson(rest);
        println(`Revoked '${removed.name}' (${removed.id}).`);
      })
    );

  return remote;
}

/**
 * Polls a card until it settles. A settled card that was never seen busy and
 * changed within the last `startGraceMs` may be a task still launching, so it
 * counts as finished only once that grace has passed.
 */
export async function waitForCard(
  c: RemoteClient,
  cardId: string,
  io: Pick<RemoteIO, "sleep" | "now">,
  opts: WaitOptions & { onPoll?: () => Promise<void> }
): Promise<{ card: RemoteCard; timedOut: boolean }> {
  const start = io.now();
  let seenBusy = false;
  for (;;) {
    if (opts.onPoll) await opts.onPoll();
    const card = await c.card(cardId);
    const now = io.now();
    if (!cardSettled(card)) {
      seenBusy = true;
    } else {
      const changedAt = Date.parse(card.lastActivity ?? card.updatedAt);
      const quietSince = Number.isFinite(changedAt) && now - changedAt >= opts.startGraceMs;
      if (seenBusy || quietSince || now - start >= opts.startGraceMs) return { card, timedOut: false };
    }
    if (opts.timeoutMs !== undefined && now - start >= opts.timeoutMs) return { card, timedOut: true };
    await io.sleep(opts.intervalMs);
  }
}

/** The WebSocket URL of a card's terminal, sized to this terminal. */
export function terminalSocketUrl(baseUrl: string, token: string, cardId: string, session?: string): string {
  const params = new URLSearchParams({
    cols: String(process.stdout.columns || 80),
    rows: String(process.stdout.rows || 24),
    token,
  });
  if (session) params.set("session", session);
  const ws = baseUrl.replace(/^http/i, "ws");
  return `${ws}/v1/cards/${encodeURIComponent(cardId)}/terminal?${params.toString()}`;
}

/**
 * Turns the tty's LF to CRLF output translation (ONLCR) on or off. Node's
 * raw mode leaves it on, and a full-screen program on the other side moves
 * down a row with a bare LF that must keep the column: translated, every
 * such row starts at column 0 and the screen draws shifted.
 */
function setOutputNewlineTranslation(on: boolean): void {
  spawnSync("stty", [on ? "onlcr" : "-onlcr"], { stdio: ["inherit", "ignore", "ignore"] });
}

/**
 * Bridges this tty to a remote terminal: raw keystrokes out, bytes in,
 * resizes as text frames. Resolves with 0 when the server closes the
 * terminal and 1 when the connection fails.
 */
export function attachTerminal(url: string): Promise<number> {
  const WS = (globalThis as { WebSocket?: new (url: string) => any }).WebSocket;
  if (!WS) throw new RemoteCliError("This Node has no WebSocket; use Node 22 or newer.");
  return new Promise((resolve) => {
    const ws = new WS(url);
    ws.binaryType = "arraybuffer";
    const stdin = process.stdin;
    let opened = false;
    const restore = () => {
      if (stdin.isTTY) {
        stdin.setRawMode(false);
        setOutputNewlineTranslation(true);
      }
      stdin.pause();
      process.stdout.off("resize", onResize);
    };
    const onResize = () => {
      if (ws.readyState === 1) {
        ws.send(JSON.stringify({ type: "resize", cols: process.stdout.columns, rows: process.stdout.rows }));
      }
    };
    ws.onopen = () => {
      opened = true;
      // The size in the URL is the one when the terminal started; a resize
      // since then (the view laying out) would otherwise never reach the
      // remote pty, and a full-screen program there draws for the wrong size.
      onResize();
      if (stdin.isTTY) {
        stdin.setRawMode(true);
        setOutputNewlineTranslation(false);
      }
      stdin.resume();
      stdin.on("data", (chunk: Buffer) => {
        if (ws.readyState === 1) ws.send(chunk);
      });
      process.stdout.on("resize", onResize);
    };
    ws.onmessage = (event: { data: ArrayBuffer | string }) => {
      process.stdout.write(typeof event.data === "string" ? event.data : Buffer.from(event.data));
    };
    ws.onerror = () => {};
    ws.onclose = (event: { code: number; reason: string }) => {
      restore();
      if (!opened || (event.code !== 1000 && event.code !== 1001)) {
        process.stderr.write(`\r\nTerminal connection closed (${event.code}${event.reason ? `: ${event.reason}` : ""}).\r\n`);
        resolve(1);
      } else {
        resolve(0);
      }
    };
  });
}
