/**
 * Where the helper keeps things: the plugin's data directory (`devices.json`, `config.json`, `cursors.json`,
 * `boxd.log`, `boxd.json`), the settings in `config.json`, and files other processes read, which are always
 * written through a temporary file and a rename.
 */
import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";

export const PLUGIN_ID = "boxes";
export const DEFAULT_PORT = 7431;

type Env = Record<string, string | undefined>;

/**
 * The plugin's data directory: `BOXES_DATA` when set; else what Tern hands this plugin's processes
 * (`TERN_PLUGIN_DATA`, which names another plugin's folder when that plugin runs the command line, and is then
 * passed over); else Tern's own place for it.
 */
export function dataDir(env: Env = process.env): string {
  if (env.BOXES_DATA) return resolve(env.BOXES_DATA);
  if (env.TERN_PLUGIN_DATA && basename(resolve(env.TERN_PLUGIN_DATA)) === PLUGIN_ID)
    return resolve(env.TERN_PLUGIN_DATA);
  if (env.TERN_CONFIG_DIR) return join(env.TERN_CONFIG_DIR, "plugin-data", PLUGIN_ID);
  if (process.platform === "win32")
    return join(env.LOCALAPPDATA || join(homedir(), "AppData", "Local"), "Tern", "plugin-data", PLUGIN_ID);
  if (process.platform === "darwin")
    return join(homedir(), "Library", "Application Support", "Tern", "plugin-data", PLUGIN_ID);
  return join(env.XDG_STATE_HOME || join(homedir(), ".local", "state"), "tern", "plugin-data", PLUGIN_ID);
}

/** `input` as an absolute path: `~` is the user's home, anything else relative to `cwd`. */
export function absolutePath(cwd: string, input: string): string {
  if (input === "~") return homedir();
  if (input.startsWith("~/") || input.startsWith("~\\")) return join(homedir(), input.slice(2));
  return resolve(cwd, input);
}

/** Writes a file other processes read: whole, or not at all. */
export function writeAtomic(file: string, content: string | Uint8Array): void {
  mkdirSync(dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  writeFileSync(temporary, content);
  try {
    renameSync(temporary, file);
  } catch (error) {
    rmSync(temporary, { force: true });
    throw error;
  }
}

/** `config.json`: every key is optional. */
export interface Config {
  port?: number;
  /** The folder that holds one home per box. */
  homes?: string;
  /** The folder with signed firmware releases; releases are offered only once it is set. */
  releases?: string;
  /** The bun the Tern half starts the helper with. */
  bun?: string;
}

const CONFIG_KEYS = ["port", "homes", "releases", "bun"] as const;

export const configFile = (dir: string) => join(dir, "config.json");
export const defaultHomes = () => join(homedir(), "Documents", "Boxes");

/** The settings and what is wrong with the file; a wrong or unknown key is left out and named. */
export function readConfig(dir: string): { config: Config; problems: string[] } {
  let text: string;
  try {
    text = readFileSync(configFile(dir), "utf8");
  } catch {
    return { config: {}, problems: [] };
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(text.replace(/^\uFEFF/, ""));
  } catch {
    return { config: {}, problems: ["config.json is not JSON; it is ignored until it is fixed."] };
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed))
    return { config: {}, problems: ["config.json must be a JSON object; it is ignored until it is fixed."] };
  const raw = parsed as Record<string, unknown>;
  const config: Config = {};
  const problems: string[] = [];
  for (const key of Object.keys(raw))
    if (!(CONFIG_KEYS as readonly string[]).includes(key))
      problems.push(`config.json has an unknown key "${key}" (known: ${CONFIG_KEYS.join(", ")}).`);
  if (raw.port !== undefined) {
    if (typeof raw.port === "number" && Number.isInteger(raw.port) && raw.port > 0 && raw.port < 65536)
      config.port = raw.port;
    else problems.push('config.json: "port" must be a whole number from 1 to 65535.');
  }
  for (const key of ["homes", "releases", "bun"] as const) {
    const value = raw[key];
    if (value === undefined) continue;
    if (typeof value === "string" && value.trim() !== "") config[key] = value.trim();
    else problems.push(`config.json: "${key}" must be a path.`);
  }
  return { config, problems };
}

export function writeConfig(dir: string, config: Config): void {
  writeAtomic(configFile(dir), `${JSON.stringify(config, null, 2)}\n`);
}

/** The port the daemon listens on: `BOXES_PORT` wins over `config.json`. */
export function portOf(config: Config, env: Env = process.env): number {
  const asked = Number(env.BOXES_PORT);
  if (Number.isInteger(asked) && asked > 0 && asked < 65536) return asked;
  return config.port ?? DEFAULT_PORT;
}

/** The homes folder in use: the configured one (`~` is the user's home), else `~/Documents/Boxes`. */
export const homesOf = (config: Config) =>
  config.homes ? absolutePath(homedir(), config.homes) : defaultHomes();
