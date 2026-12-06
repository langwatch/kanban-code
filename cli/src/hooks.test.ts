import { test, describe, beforeEach, afterEach } from "node:test";
import { strict as assert } from "node:assert";
import { mkdtempSync, rmSync, readFileSync, writeFileSync, mkdirSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { installHooks, areHooksInstalled, HOOK_EVENTS, dedupeKanbanHooks } from "./hooks.js";

describe("hook installer (sandboxed)", () => {
  let home: string;
  let claudeDir: string;
  let settings: string;

  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "kanban-hooks-home-"));
    claudeDir = mkdtempSync(join(tmpdir(), "kanban-hooks-claude-"));
    settings = join(claudeDir, "settings.json");
    process.env.KANBAN_CODE_HOME = home;
    process.env.CLAUDE_CONFIG_DIR = claudeDir;
    process.env.LANGWATCH_ATTRIBUTE_PROVIDERS_DIR = join(home, "attribute-providers");
  });
  afterEach(() => {
    delete process.env.KANBAN_CODE_HOME;
    delete process.env.CLAUDE_CONFIG_DIR;
    delete process.env.LANGWATCH_ATTRIBUTE_PROVIDERS_DIR;
    rmSync(home, { recursive: true, force: true });
    rmSync(claudeDir, { recursive: true, force: true });
  });

  test("registers all events + statusline and deploys executable scripts", () => {
    const r = installHooks();
    const root = JSON.parse(readFileSync(settings, "utf-8"));
    for (const event of HOOK_EVENTS) {
      const cmds = root.hooks[event].flatMap((g: any) => g.hooks.map((h: any) => h.command));
      assert.ok(cmds.includes(r.hookScriptPath), `${event} missing hook`);
    }
    assert.equal(root.statusLine.command, r.statuslinePath);
    assert.ok(areHooksInstalled(undefined, r.hookScriptPath));
    // scripts exist and are executable
    assert.ok(statSync(r.hookScriptPath).mode & 0o111);
    assert.ok(statSync(r.statuslinePath).mode & 0o111);
  });

  test("is idempotent: no duplicate hook entries on repeat install", () => {
    installHooks();
    const r = installHooks();
    const root = JSON.parse(readFileSync(settings, "utf-8"));
    const stopHooks = root.hooks.Stop.flatMap((g: any) => g.hooks).filter(
      (h: any) => h.command === r.hookScriptPath
    );
    assert.equal(stopHooks.length, 1);
  });

  test("a hook call naming another machine's home counts: no second entry next to it", () => {
    writeFileSync(
      settings,
      JSON.stringify({
        hooks: { Stop: [{ matcher: "", hooks: [{ type: "command", command: "/Users/someone/.kanban-code/hook.sh" }] }] },
      })
    );
    installHooks();
    const root = JSON.parse(readFileSync(settings, "utf-8"));
    assert.deepEqual(
      root.hooks.Stop.flatMap((g: any) => g.hooks.map((h: any) => h.command)),
      ["/Users/someone/.kanban-code/hook.sh"]
    );
  });

  test("repeated Kanban entries are dropped, other tools' entries stay in place", () => {
    const kanban = { type: "command", command: "/Users/me/.kanban-code/hook.sh" };
    const other = { type: "command", command: "/Users/me/.siesta/refresh-wake.sh" };
    writeFileSync(
      settings,
      JSON.stringify({
        hooks: {
          SessionStart: [{ matcher: "", hooks: [kanban, other, kanban] }],
          Stop: [{ matcher: "", hooks: [kanban, kanban] }, { matcher: "", hooks: [kanban] }],
        },
      })
    );
    installHooks();
    const root = JSON.parse(readFileSync(settings, "utf-8"));
    assert.deepEqual(root.hooks.SessionStart, [{ matcher: "", hooks: [kanban, other] }]);
    assert.deepEqual(root.hooks.Stop, [{ matcher: "", hooks: [kanban] }]);
  });

  test("dedupe leaves a file without repeats as it is", () => {
    const hooks: Record<string, any[]> = {
      PreToolUse: [
        { matcher: "Bash", hooks: [{ type: "command", command: "/h/.kanban-code/vault-hook.sh", timeout: 900 }] },
        { matcher: "", hooks: [{ type: "command", command: "/h/.kanban-code/hook.sh" }] },
      ],
    };
    const before = JSON.stringify(hooks);
    assert.equal(dedupeKanbanHooks(hooks), 0);
    assert.equal(JSON.stringify(hooks), before);
  });

  test("preserves unrelated settings and pre-existing hooks", () => {
    mkdirSync(claudeDir, { recursive: true });
    writeFileSync(
      settings,
      JSON.stringify({
        model: "opus",
        hooks: { Stop: [{ matcher: "", hooks: [{ type: "command", command: "/other/tool.sh" }] }] },
      })
    );
    const r = installHooks();
    const root = JSON.parse(readFileSync(settings, "utf-8"));
    assert.equal(root.model, "opus");
    const stopCmds = root.hooks.Stop.flatMap((g: any) => g.hooks.map((h: any) => h.command));
    assert.ok(stopCmds.includes("/other/tool.sh"), "pre-existing hook preserved");
    assert.ok(stopCmds.includes(r.hookScriptPath), "ours added");
  });
});
