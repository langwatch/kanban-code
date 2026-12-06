import { test, describe, beforeEach, afterEach } from "node:test";
import { strict as assert } from "node:assert";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  KANBAN_ATTRIBUTE_PROVIDER,
  attributeProviderPath,
  installAttributeProvider,
} from "./langwatch-attributes.js";

describe("LangWatch attribute provider", () => {
  let home: string;
  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "kanban-lw-provider-"));
  });
  afterEach(() => rmSync(home, { recursive: true, force: true }));

  const run = (path: string, payload: unknown, env: Record<string, string> = {}) =>
    JSON.parse(
      execFileSync(path, {
        input: JSON.stringify(payload),
        env: { PATH: process.env.PATH ?? "", ...env },
      }).toString()
    );

  test("writes nothing on a machine without LangWatch", () => {
    assert.equal(installAttributeProvider(home, {}), null);
    assert.equal(existsSync(join(home, ".langwatch")), false);
  });

  test("writes an executable provider once, under ~/.langwatch", () => {
    mkdirSync(join(home, ".langwatch"));
    const path = installAttributeProvider(home, {});
    assert.equal(path, join(home, ".langwatch", "attribute-providers", "kanban"));
    assert.ok(statSync(path!).mode & 0o111);
    assert.equal(readFileSync(path!, "utf-8"), KANBAN_ATTRIBUTE_PROVIDER);
    assert.equal(installAttributeProvider(home, {}), null);
  });

  test("follows the folder LangWatch is told to use", () => {
    const dir = join(home, "elsewhere");
    assert.equal(
      attributeProviderPath(home, { LANGWATCH_ATTRIBUTE_PROVIDERS_DIR: dir }),
      join(dir, "kanban")
    );
  });

  describe("the provider", () => {
    let path: string;
    beforeEach(() => {
      mkdirSync(join(home, ".langwatch"));
      path = installAttributeProvider(home, {})!;
    });

    test("names a titled conversation and the card", () => {
      const out = run(
        path,
        { prompt: '[conversation swift-otter "Fix the login"] hi\n(reply with: kanban reply swift-otter "<answer>")' },
        { KANBAN_CARD_ID: "card_123" }
      );
      assert.deepEqual(out, {
        "kanban.card": "card_123",
        "kanban.conversation": "swift-otter",
        "kanban.conversation_title": "Fix the login",
      });
    });

    test("names an untitled conversation and one quoting a message", () => {
      assert.deepEqual(run(path, { prompt: "[conversation swift-otter, new] hi" }), {
        "kanban.conversation": "swift-otter",
      });
      assert.deepEqual(
        run(path, { prompt: "[conversation calm-heron \"Deploy\", continues your message \"ok\"] go" }),
        { "kanban.conversation": "calm-heron", "kanban.conversation_title": "Deploy" }
      );
    });

    test("says nothing about a prompt of Main or a payload it cannot read", () => {
      assert.deepEqual(run(path, { prompt: "just do it" }), {});
      assert.deepEqual(run(path, { prompt: "see [conversation swift-otter] later" }), {});
      assert.deepEqual(
        JSON.parse(execFileSync(path, { input: "not json", env: { PATH: process.env.PATH ?? "" } }).toString()),
        {}
      );
    });
  });
});
