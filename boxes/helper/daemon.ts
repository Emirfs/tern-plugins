/**
 * `boxd`, the process: `bun helper/daemon.ts`. It is the only one that holds the link to the brokers, and the
 * port is what makes it the only one: it serves nothing and connects nowhere before it holds the port of its
 * data directory.
 *
 * - A healthy `boxd` of this build already on the port: this one exits 0 and does nothing.
 * - A `boxd` of another build on the port, or one left on another port after the port setting changed
 *   (`boxd.json` remembers where the last one listened): it is asked to stop and waited for (its process is
 *   ended if it does not go), then this one takes the port.
 * - Anything else on the port: this one exits 1 with a line in `boxd.log`.
 * - Something fails once the port is held (the boxes cannot be read, `boxd.json` cannot be written, the start
 *   throws): it lets go of the port and exits 1 with a line in `boxd.log`, instead of staying as a server that
 *   answers nothing useful.
 *
 * Its output goes to `<data>/boxd.log`; it needs no console.
 */
import { mkdirSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { buildHash, pluginVersion } from "./build.ts";
import { probe, retire, samePath } from "./client.ts";
import { errorText } from "./errors.ts";
import { LogFile } from "./log.ts";
import { dataDir, portOf, readConfig, writeAtomic } from "./paths.ts";
import { osSecretStore } from "./secrets.ts";
import { Service } from "./service.ts";

const dir = dataDir();
mkdirSync(dir, { recursive: true });
const log = new LogFile(join(dir, "boxd.log"));
console.log = (...message: unknown[]) => log.write(...message);
console.error = (...message: unknown[]) => log.write("error:", ...message);
console.warn = console.error;
process.on("uncaughtException", (error) => log.write("error: uncaught:", error));
process.on("unhandledRejection", (error) => log.write("error: unhandled rejection:", error));

const port = portOf(readConfig(dir).config);
const build = buildHash();
/** Where the daemon of this data directory listens: `{"pid": n, "port": n, "build": "…", "startedAt": ISO}`. */
const placeFile = join(dir, "boxd.json");

/** Where the last daemon of this data directory said it listens, and which process it was. */
function lastPlace(): { port?: number; pid?: number } {
  try {
    const { port: last, pid } = JSON.parse(readFileSync(placeFile, "utf8")) as { port?: unknown; pid?: unknown };
    return {
      ...(typeof last === "number" ? { port: last } : {}),
      ...(typeof pid === "number" ? { pid } : {}),
    };
  } catch {
    return {};
  }
}

function leave(code: number, why: string): never {
  log.write(why);
  process.exit(code);
}

/** Ends whatever `boxd` of this data directory is in the way; exits when a healthy one of this build is there. */
async function takeOver(): Promise<void> {
  for (const where of new Set([lastPlace().port ?? port, port])) {
    const found = await probe(where);
    if (found.state === "none") continue;
    if (found.state === "foreign") {
      if (where === port) leave(1, `Port ${port} is used by another program; boxd cannot start.`);
      continue;
    }
    if (!samePath(found.health.data, dir)) {
      if (where === port) leave(1, `Port ${port} is used by a boxd for ${found.health.data}; boxd cannot start.`);
      continue;
    }
    if (where === port && found.health.build === build) process.exit(0);
    log.write(`Replacing boxd ${found.health.build} (pid ${found.health.pid}) on port ${where}.`);
    await retire(where, found.health.pid);
  }
}

await takeOver();

let service: Service | undefined;
let server: ReturnType<typeof Bun.serve> | undefined;
for (let attempt = 0; !server; attempt++) {
  try {
    server = Bun.serve({
      hostname: "127.0.0.1",
      port,
      fetch: (request, listener) =>
        service?.fetch(request, listener) ??
        new Response(JSON.stringify({ ok: false, error: "boxd is starting." }), { status: 503 }),
      error: (error) => {
        log.write("error: a request failed:", error);
        return new Response(JSON.stringify({ ok: false, error: errorText(error) }), { status: 500 });
      },
    });
  } catch (error) {
    // Another one started at the same moment and won, or the one that just stopped still lets go of the port.
    const found = await probe(port);
    if (found.state === "boxd" && found.health.build === build && samePath(found.health.data, dir)) process.exit(0);
    if (attempt >= 20) leave(1, `Port ${port} could not be taken: ${errorText(error)}`);
    await Bun.sleep(250);
  }
}

const held = server;
let leaving = false;
/** Closes the link, lets go of the port and ends the process. */
function leaveWith(code: number, why: string): void {
  if (leaving) return;
  leaving = true;
  // The link closes before the port is let go: whoever takes the port next is alone on the brokers.
  try {
    service?.stop();
  } catch (error) {
    log.write("error: stopping failed:", error);
  }
  void held
    .stop(true)
    .catch(() => {})
    .finally(() => {
      if (lastPlace().pid === process.pid) rmSync(placeFile, { force: true });
      log.write(why);
      process.exit(code);
    });
}

try {
  service = new Service({
    dataDir: dir,
    secrets: osSecretStore(),
    version: pluginVersion(),
    build,
    port,
    stop: () => leaveWith(0, "boxd stopped."),
  });
  writeAtomic(placeFile, `${JSON.stringify({ pid: process.pid, port, build, startedAt: new Date().toISOString() })}\n`);
  process.on("SIGINT", () => leaveWith(0, "boxd stopped."));
  process.on("SIGTERM", () => leaveWith(0, "boxd stopped."));
  await service.start();
} catch (error) {
  leaveWith(1, `error: boxd could not start and gave the port back: ${errorText(error)}`);
}
