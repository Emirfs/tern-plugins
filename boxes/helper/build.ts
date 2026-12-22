/**
 * Which helper this is: the plugin's version (from `plugin.toml`) and a hash of the helper's source files
 * (names, sizes, modification times). A running daemon whose hash differs from the files on disk is an old
 * one: the next `ensure` replaces it.
 */
import { createHash } from "node:crypto";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";

export const HELPER_DIR = import.meta.dir;

function sources(dir: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (entry.name !== "node_modules") sources(path, out);
    } else if (entry.name.endsWith(".ts") && !entry.name.endsWith(".test.ts")) out.push(path);
  }
  return out;
}

export function buildHash(dir: string = HELPER_DIR): string {
  const hash = createHash("sha256");
  for (const path of sources(dir).sort()) {
    const info = statSync(path);
    hash.update(`${relative(dir, path).replaceAll("\\", "/")}|${info.size}|${Math.floor(info.mtimeMs)}\n`);
  }
  return hash.digest("hex").slice(0, 16);
}

/** The `version = "…"` of the plugin this helper belongs to; `0.0.0` when it runs outside one. */
export function pluginVersion(dir: string = HELPER_DIR): string {
  try {
    return /^version\s*=\s*"([^"]+)"/m.exec(readFileSync(join(dir, "..", "plugin.toml"), "utf8"))?.[1] ?? "0.0.0";
  } catch {
    return "0.0.0";
  }
}
