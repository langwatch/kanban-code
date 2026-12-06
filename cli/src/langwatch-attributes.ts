import { chmodSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

/// Overrides the providers folder, as the LangWatch plugin reads it.
export const ATTRIBUTE_PROVIDERS_DIR_VAR = "LANGWATCH_ATTRIBUTE_PROVIDERS_DIR";

/// The `kanban` attribute provider for the LangWatch Claude Code plugin. On
/// every prompt the plugin runs it with the hook payload on stdin and stamps
/// what it prints on that turn's calls. Kept the same as
/// LangWatchAttributeProvider.script in the Swift core.
export const KANBAN_ATTRIBUTE_PROVIDER = String.raw`#!/usr/bin/env node
// Kanban Code attribute provider for the LangWatch Claude Code plugin.
// Prints the Kanban conversation a prompt came from and the card the
// session runs on, read from the UserPromptSubmit payload on stdin.
let input = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => { input += chunk; });
process.stdin.on("end", () => {
  const out = {};
  const card = process.env.KANBAN_CARD_ID;
  if (card) out["kanban.card"] = card;
  let prompt = "";
  try { prompt = String(JSON.parse(input).prompt ?? ""); } catch {}
  const m = /^\[conversation ([a-z0-9-]{1,64})(?: "([^"\n]*)")?[,\]]/.exec(prompt);
  if (m && m[1].includes("-")) {
    out["kanban.conversation"] = m[1];
    if (m[2]) out["kanban.conversation_title"] = m[2].slice(0, 200);
  }
  process.stdout.write(JSON.stringify(out));
});
`;

/// Where the provider goes, or null when LangWatch is not set up here.
export function attributeProviderPath(
  home: string = homedir(),
  env: NodeJS.ProcessEnv = process.env
): string | null {
  const dir = env[ATTRIBUTE_PROVIDERS_DIR_VAR];
  if (dir) return join(dir, "kanban");
  const langwatch = join(home, ".langwatch");
  if (!existsSync(langwatch) || !statSync(langwatch).isDirectory()) return null;
  return join(langwatch, "attribute-providers", "kanban");
}

/// Write the provider when it is missing or a release changed it. Returns
/// the path written, or null when nothing was written.
export function installAttributeProvider(
  home: string = homedir(),
  env: NodeJS.ProcessEnv = process.env
): string | null {
  const path = attributeProviderPath(home, env);
  if (path === null) return null;
  if (existsSync(path) && readFileSync(path, "utf-8") === KANBAN_ATTRIBUTE_PROVIDER) return null;
  try {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, KANBAN_ATTRIBUTE_PROVIDER);
    chmodSync(path, 0o755);
    return path;
  } catch {
    return null;
  }
}
