/**
 * The command line's side of the daemon: is it there (`probe`), make sure it runs (`ensureDaemon`), ask it
 * something (`rpc`), end it (`retire`).
 */
import { spawn } from "node:child_process";
import { mkdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { buildHash, HELPER_DIR } from "./build.ts";
import { errorText, RequestError } from "./errors.ts";
import { configFile, dataDir, portOf, readConfig } from "./paths.ts";
import type { Health } from "./service.ts";

/** How long `ensure` waits for a daemon it started (which may first have to end an old one). */
const START_MS = 25_000;
/** How long a daemon gets to stop by itself before its process is ended. */
const STOP_MS = 10_000;

export const urlOf = (port: number, path: string) => `http://127.0.0.1:${port}${path}`;

/** Whether two paths name the same folder (Windows does not tell upper from lower case). */
export function samePath(a: string, b: string): boolean {
  const [left, right] = [resolve(a), resolve(b)];
  return process.platform === "win32" ? left.toLowerCase() === right.toLowerCase() : left === right;
}

/** What answers on a port: nothing, a `boxd`, or another program. */
export type Probe = { state: "none" } | { state: "boxd"; health: Health } | { state: "foreign" };

export async function probe(port: number, timeoutMs = 2_000): Promise<Probe> {
  let response: Response;
  try {
    response = await fetch(urlOf(port, "/health"), { signal: AbortSignal.timeout(timeoutMs) });
  } catch (error) {
    // A program that accepts the connection and says nothing holds the port as well.
    return error instanceof Error && error.name === "TimeoutError" ? { state: "foreign" } : { state: "none" };
  }
  const health = (await response.json().catch(() => undefined)) as Partial<Health> | undefined;
  return health?.name === "boxd" && typeof health.build === "string" && typeof health.pid === "number"
    ? { state: "boxd", health: health as Health }
    : { state: "foreign" };
}

const alive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

/**
 * Ends the `boxd` on a port: asks it to stop (it closes its link to the brokers first), waits until it is gone,
 * and ends its process when it does not go by itself.
 */
export async function retire(port: number, pid: number): Promise<void> {
  await fetch(urlOf(port, "/stop"), { method: "POST", signal: AbortSignal.timeout(3_000) }).catch(() => {});
  const deadline = Date.now() + STOP_MS;
  while (Date.now() < deadline) {
    const found = await probe(port, 500);
    if (!(found.state === "boxd" && found.health.pid === pid) && !alive(pid)) return;
    await Bun.sleep(100);
  }
  if (alive(pid)) process.kill(pid);
  await Bun.sleep(300);
}

/** Starts `boxd` as a process of its own: no console window, and it outlives whoever started it. */
function spawnDaemon(dir: string): void {
  mkdirSync(dir, { recursive: true });
  spawn(process.execPath, [join(HELPER_DIR, "daemon.ts")], {
    // Its own folder, so it holds no other folder open.
    cwd: dir,
    detached: true,
    stdio: "ignore",
    windowsHide: true,
  }).unref();
}

/** Where the daemon of this data directory is reached. */
export function place(): { dir: string; port: number } {
  const dir = dataDir();
  return { dir, port: portOf(readConfig(dir).config) };
}

/**
 * Makes sure a `boxd` of this build runs for this data directory and returns its health. One of another build
 * is replaced: the daemon that starts ends it first, so the link to the brokers is never held twice.
 */
export async function ensureDaemon(): Promise<Health> {
  const { dir, port } = place();
  const build = buildHash();
  const found = await probe(port);
  const elsewhere = `set "port" in ${configFile(dir)} (or BOXES_PORT) to a free one`;
  if (found.state === "foreign") throw new RequestError(`Port ${port} is used by another program; ${elsewhere}.`);
  if (found.state === "boxd") {
    if (!samePath(found.health.data, dir))
      throw new RequestError(`Port ${port} is used by a boxd for ${found.health.data}; ${elsewhere}.`);
    if (found.health.build === build) return found.health;
  }
  spawnDaemon(dir);
  const deadline = Date.now() + START_MS;
  while (Date.now() < deadline) {
    await Bun.sleep(150);
    const now = await probe(port, 1_000);
    if (now.state === "boxd" && now.health.build === build && samePath(now.health.data, dir)) return now.health;
  }
  throw new RequestError(`boxd did not start on port ${port}; see ${join(dir, "boxd.log")}.`);
}

/** One `/rpc` operation: its data, or the daemon's sentence as an error. */
export async function rpc(port: number, op: string, args: Record<string, unknown> = {}): Promise<unknown> {
  let answer: { ok?: boolean; data?: unknown; error?: unknown };
  try {
    const response = await fetch(urlOf(port, "/rpc"), {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ op, ...args }),
      // A board may take minutes (a restore); the daemon's own timeouts end the call.
      signal: AbortSignal.timeout(180_000),
    });
    answer = (await response.json()) as typeof answer;
  } catch (error) {
    throw new RequestError(`boxd did not answer: ${errorText(error)}`);
  }
  if (answer.ok !== true) throw new RequestError(String(answer.error ?? "boxd refused the request."));
  return answer.data;
}
