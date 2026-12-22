/**
 * The command line of the boxes helper: `bun helper/cli.ts <command>`.
 *
 *   ensure                                  start or replace the daemon; print its health
 *   stop                                    stop it
 *   health                                  print its health, or say it is not running (exit 1)
 *   list                                    one line per box
 *   events <box> [--limit N] [--heartbeats] its events, newest first
 *   status <box>                            read its status now
 *   cmd <box> <line…>                       send one allowed command line
 *   news --cursor <name> [--box <box>]      what happened since this cursor last asked; nothing when quiet
 *   import <devices.json>                   add the boxes of a devices.json
 *   mcp                                     the tools for agents, as an MCP stdio server
 *   doctor                                  check what the helper needs
 *
 * Human text on stdout, `--json` for the daemon's raw data. Exit status 0, or 1 with one line on stderr.
 */
import { resolve } from "node:path";
import { ensureDaemon, place, probe, retire, rpc, samePath, urlOf } from "./client.ts";
import { doctor } from "./doctor.ts";
import { errorText, RequestError } from "./errors.ts";
import { MCP_ROOT_HEADER } from "./mcp.ts";
import { osSecretStore } from "./secrets.ts";
import type { Device, Health } from "./service.ts";

const USAGE =
  "Usage: bun cli.ts ensure | stop | health | list | events <box> [--limit N] [--heartbeats] | status <box> | cmd <box> <line…> | news --cursor <name> [--box <box>] | import <devices.json> | mcp | doctor   (--json: raw data)";

/** The arguments without the flags, and the flags: `--name value`, or `--name` alone for those in `bare`. */
function parse(argv: string[], bare: readonly string[]): { words: string[]; flags: Record<string, string> } {
  const words: string[] = [];
  const flags: Record<string, string> = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i] as string;
    if (!arg.startsWith("--")) words.push(arg);
    else if (bare.includes(arg.slice(2))) flags[arg.slice(2)] = "true";
    else {
      const value = argv[++i];
      if (value === undefined) throw new RequestError(`${arg} needs a value.`);
      flags[arg.slice(2)] = value;
    }
  }
  return { words, flags };
}

const pad = (n: number) => String(n).padStart(2, "0");
function localTime(iso: string | undefined): string {
  if (!iso) return "never";
  const at = new Date(iso);
  return `${at.getFullYear()}-${pad(at.getMonth() + 1)}-${pad(at.getDate())} ${pad(at.getHours())}:${pad(at.getMinutes())}`;
}

function boxLine(box: Device): string {
  const firmware = typeof box.info?.firmware === "string" ? box.info.firmware : "?";
  const faults =
    box.faults.length > 0 ? box.faults.map((fault) => `${fault.code} ${fault.title}`).join("; ") : "none";
  return `${box.online ? "online " : "offline"}  ${box.label}  ${box.id}  board ${box.board ?? "?"}  firmware ${firmware}  last seen ${localTime(box.lastSeen)}  faults: ${faults}`;
}

/** The daemon of this data directory, when it answers. One of another data directory on the port is never touched. */
async function ours(): Promise<{ port: number; health?: Health }> {
  const { dir, port } = place();
  const found = await probe(port);
  if (found.state !== "boxd") return { port };
  if (!samePath(found.health.data, dir))
    throw new RequestError(`Port ${port} is used by a boxd for ${found.health.data}, not for ${dir}; it was left alone.`);
  return { port, health: found.health };
}

/** Whether nothing at all took a request: only then is sending it again sure not to do a thing twice. */
function refused(error: unknown): boolean {
  const code = typeof error === "object" && error !== null && "code" in error ? error.code : undefined;
  return code === "ConnectionRefused" || code === "ECONNREFUSED";
}

/** The MCP stdio server: each JSON-RPC line goes to the daemon's `POST /mcp`, each answer comes back as a line. */
async function bridge(): Promise<void> {
  let port = (await ensureDaemon()).port;
  /** One message to the daemon; its answer as one line, or nothing for a message that takes none. */
  const exchange = async (line: string): Promise<string | undefined> => {
    const response = await fetch(urlOf(port, "/mcp"), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        // Encoded: a header takes no letters like ş or ı, a folder's name does.
        [MCP_ROOT_HEADER]: encodeURIComponent(process.cwd()),
      },
      body: line,
    });
    if (response.status === 202) return undefined;
    const body = await response.text();
    if (!(response.headers.get("content-type") ?? "").includes("text/event-stream")) return body.trim();
    // A tool call's answer comes as an event stream: comment lines, then the one message.
    const message = body
      .split("\n")
      .filter((part) => part.startsWith("data:"))
      .map((part) => part.slice(5).trim())
      .join("");
    if (!message) throw new Error("the answer ended before it came");
    return message;
  };
  /** Never rejects: a message with an id that could not be answered gets an error under that id. */
  const forward = async (line: string): Promise<void> => {
    try {
      let answer: string | undefined;
      try {
        answer = await exchange(line);
      } catch (error) {
        // No daemon on the port (the plugin was updated, the computer slept): once more with a fresh one.
        // A call the daemon had taken is not sent again: the board may have done it already.
        if (!refused(error)) throw error;
        port = (await ensureDaemon()).port;
        answer = await exchange(line);
      }
      if (answer) console.log(answer);
    } catch (error) {
      let id: unknown;
      try {
        id = (JSON.parse(line) as { id?: unknown }).id;
      } catch {
        // Not JSON: nothing to answer to.
      }
      if (id !== undefined && id !== null)
        console.log(
          JSON.stringify({
            jsonrpc: "2.0",
            id,
            error: { code: -32_000, message: `The boxes daemon did not answer: ${errorText(error)}` },
          }),
        );
    }
  };
  const running = new Set<Promise<void>>();
  for await (const line of console) {
    if (!line.trim()) continue;
    // Not awaited: a slow tool call does not hold up the next message.
    const call = forward(line).then(() => void running.delete(call));
    running.add(call);
  }
  await Promise.all(running);
}

async function main(argv: string[]): Promise<number> {
  const { words, flags } = parse(argv, ["json", "heartbeats"]);
  const [command, ...rest] = words;
  const print = (data: unknown, human: () => string) =>
    console.log(flags.json ? JSON.stringify(data) : human());
  /** One operation of a daemon that is made sure to run first. */
  const ask = async (op: string, args: Record<string, unknown> = {}) => rpc((await ensureDaemon()).port, op, args);
  const box = () => {
    if (!rest[0]) throw new RequestError(`${command} needs a box: its id, label or alias.`);
    return rest[0];
  };
  switch (command) {
    case "ensure":
      console.log(JSON.stringify(await ensureDaemon()));
      return 0;
    case "stop": {
      const { port, health } = await ours();
      if (!health) console.log("boxd is not running.");
      else {
        await retire(port, health.pid);
        console.log("boxd stopped.");
      }
      return 0;
    }
    case "health": {
      const { health } = await ours();
      if (!health) throw new RequestError("boxd is not running.");
      console.log(JSON.stringify(health));
      return 0;
    }
    case "list": {
      const boxes = (await ask("list")) as Device[];
      print(boxes, () =>
        boxes.length === 0
          ? "No boxes yet. Add them with: import <devices.json>"
          : boxes.map(boxLine).join("\n"),
      );
      return 0;
    }
    case "events": {
      const limit = flags.limit === undefined ? undefined : Number(flags.limit);
      const data = (await ask("events", {
        box: box(),
        ...(limit === undefined ? {} : { limit }),
        heartbeats: flags.heartbeats === "true",
      })) as { events: { at: string; text: string }[] };
      print(data, () =>
        data.events.length === 0
          ? "No events."
          : data.events.map((event) => `${localTime(event.at)}  ${event.text}`).join("\n"),
      );
      return 0;
    }
    case "status": {
      const data = await ask("status", { box: box() });
      print(data, () => JSON.stringify(data, null, 2));
      return 0;
    }
    case "cmd": {
      const line = rest.slice(1).join(" ");
      if (!line) throw new RequestError("cmd needs a box and a command line, e.g. cmd lab GPIO READ 5.");
      const data = await ask("command", { box: box(), cmd: line });
      print(data, () => JSON.stringify(data, null, 2));
      return 0;
    }
    case "news": {
      if (!flags.cursor) throw new RequestError("news needs --cursor <name>.");
      const data = (await ask("news", { cursor: flags.cursor, ...(flags.box ? { box: flags.box } : {}) })) as {
        lines: string[];
      };
      // Nothing at all when there is no news: a wake check reads that as quiet.
      if (flags.json) console.log(JSON.stringify(data));
      else if (data.lines.length > 0) console.log(data.lines.join("\n"));
      return 0;
    }
    case "import": {
      if (!rest[0]) throw new RequestError("import needs the path of a devices.json.");
      const data = (await ask("import", { path: resolve(rest[0]) })) as { ids: string[] };
      print(data, () => `Imported ${data.ids.length} box(es): ${data.ids.join(", ")}.`);
      return 0;
    }
    case "mcp":
      await bridge();
      return 0;
    case "doctor": {
      const { dir, port } = place();
      const checks = await doctor({ dataDir: dir, port, secrets: osSecretStore(), probe });
      print(checks, () => checks.map((check) => `${check.ok ? "ok  " : "FAIL"}  ${check.line}`).join("\n"));
      return checks.every((check) => check.ok) ? 0 : 1;
    }
    default:
      throw new RequestError(USAGE);
  }
}

try {
  process.exitCode = await main(process.argv.slice(2));
} catch (error) {
  console.error(errorText(error).split("\n")[0]);
  process.exitCode = 1;
}
