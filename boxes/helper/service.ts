/**
 * `boxd` without its process: the boxes (`DeviceManager`), their homes, the serial ports, the cameras, the
 * `news` cursors and the MCP server, behind the loopback HTTP API the Tern plugin and the command line use
 * (`GET /health`, `GET /state`, `POST /rpc`, `POST /mcp`, `POST /stop`). `daemon.ts` gives it a port, a log file
 * and the OS credential store; tests give it a temporary folder, fakes and an in-memory store.
 */
import { mkdirSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { ProtocolCards } from "./cards.ts";
import {
  BOARD_KINDS,
  type BrokerStatus,
  CAMERA_RESOLUTIONS,
  FAULTS,
  isAllowedCommand,
  isBoardKind,
  isReadOnlyCommand,
} from "./devices/index.ts";
import { errorText, RequestError, ToolError } from "./errors.ts";
import { CameraFeeds } from "./feeds.ts";
import { DeviceHomes } from "./homes.ts";
import { DeviceManager, type DeviceManagerOptions, deviceEventText, type ManagedDevice } from "./manager.ts";
import { MCP_PATH, McpEndpoint } from "./mcp.ts";
import { News } from "./news.ts";
import { absolutePath, type Config, homesOf, readConfig, writeConfig } from "./paths.ts";
import { HomeReader } from "./reading.ts";
import type { SecretStore } from "./secrets.ts";
import { DeviceStore } from "./store.ts";
import { DEVICE_RULES, findDevice, servedTools } from "./tools.ts";
import { eventText, replyText, requestText, shownRequest, Traffic, type TrafficLine } from "./traffic.ts";
import {
  type DeviceEvent,
  type DeviceRow,
  type FirmwareKind,
  type ProtocolCard,
  requestMessage,
} from "./types.ts";
import { SerialHub, type SerialSystem, systemSerial } from "./usb-serial.ts";

/** The longest a `GET /state?wait=` is held, and how long one is held when it does not say. */
const LONG_POLL_MS = 25_000;
/** How many events a box shows in the state, and how many day files back they are looked for. */
const EVENTS_SHOWN = 20;
const RECENT_DAYS = 14;
const EVENTS_DEFAULT = 50;
const EVENTS_MAX = 500;
/** How many lines of a box's wire a pane gets, and how many of its home's events fill the wire of a daemon that just started. */
const TRAFFIC_DEFAULT = 200;
const TRAFFIC_MAX = 400;
const TRAFFIC_SEED = 40;
const FIRMWARE_KINDS: readonly string[] = ["esp", "stm", "stm-boot"];

export interface Device extends ManagedDevice {
  /** Its home folder. */
  home?: string;
  /** The serial port it is linked to. */
  port?: string;
  /** The newest 20 events but heartbeats, newest first; `text` is one line for a person. */
  events: { name: string; at: string; text: string }[];
}

export interface State {
  /** Grows by one on every change a pane would show (a box's state, an event, a job's progress, a broker's state). */
  rev: number;
  brokers: BrokerStatus[];
  /** The firmware signing key is in the credential store. */
  signingKey: boolean;
  releasesDir?: string;
  homesDir: string;
  /** Ordered by label. */
  devices: Device[];
}

export interface Health {
  ok: true;
  name: "boxd";
  version: string;
  build: string;
  pid: number;
  startedAt: string;
  data: string;
  port: number;
  problems: string[];
}

export interface ServiceOptions {
  dataDir: string;
  secrets: SecretStore;
  version: string;
  build: string;
  /** The port the API is served on, as `/health` names it. */
  port: number;
  /** What `POST /stop` does once it has answered. */
  stop(): void;
  /** One line for the daemon's log; never a key. */
  log?(line: string): void;
  manager?: DeviceManagerOptions;
  serial?: SerialSystem;
  fetch?: (url: string, init?: RequestInit) => Promise<Response>;
  now?: () => number;
  mcpKeepaliveMs?: number;
}

/** What `Bun.serve` hands its handler besides the request. */
interface Listener {
  timeout(request: Request, seconds: number): void;
}

type Args = Record<string, unknown>;

function text(args: Args, key: string): string {
  const value = args[key];
  if (typeof value !== "string" || value.trim() === "") throw new RequestError(`"${key}" is required.`);
  return value;
}

function optionalText(args: Args, key: string): string | undefined {
  const value = args[key];
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "string") throw new RequestError(`"${key}" must be text.`);
  return value;
}

/** A protocol card in a list: what it is and how much of it is known. */
const cardSummary = (card: ProtocolCard) => ({
  id: card.id,
  title: card.title,
  ...(card.medium ? { medium: card.medium } : {}),
  ...(card.brand ? { brand: card.brand } : {}),
  ...(card.model ? { model: card.model } : {}),
  confidence: card.confidence,
  commands: card.commands?.length ?? 0,
  verified: card.commands?.filter((command) => command.status === "verified").length ?? 0,
  fields: card.fields?.length ?? 0,
  examples: card.examples.length,
  updatedAt: card.updatedAt,
});

function optionalWhole(args: Args, key: string, min: number, max: number): number | undefined {
  const value = args[key];
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "number" || !Number.isInteger(value) || value < min || value > max)
    throw new RequestError(`"${key}" must be a whole number from ${min} to ${max}.`);
  return value;
}

const json = (body: unknown, status = 200): Response =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json; charset=utf-8" } });

export class Service {
  readonly #options: ServiceOptions;
  readonly #log: (line: string) => void;
  readonly #now: () => number;
  readonly #startedAt: string;
  readonly #store: DeviceStore;
  readonly #manager: DeviceManager;
  readonly #hub: SerialHub;
  readonly #feeds: CameraFeeds;
  readonly #news: News;
  readonly #mcp: McpEndpoint;
  readonly #reader: HomeReader;
  readonly #traffic = new Traffic();
  #config: Config;
  #configProblems: string[];
  #homes: DeviceHomes;
  #cards: ProtocolCards;
  /** Why a box's home could not be made or written, by box id. */
  readonly #homeProblems = new Map<string, string>();
  /** The newest events of each box but heartbeats, newest first; read from its home the first time. */
  readonly #recent = new Map<string, DeviceEvent[]>();
  #rev: number;
  readonly #waiters = new Set<() => void>();
  #stopped = false;

  constructor(options: ServiceOptions) {
    this.#options = options;
    this.#log = options.log ?? ((line) => console.log(line));
    this.#now = options.now ?? Date.now;
    this.#startedAt = new Date(this.#now()).toISOString();
    // A daemon that starts again does not count from where the last one was: a waiting pane sees the change.
    this.#rev = Math.floor(this.#now() / 1000);
    const { config, problems } = readConfig(options.dataDir);
    this.#config = config;
    this.#configProblems = problems;
    this.#homes = new DeviceHomes({ root: homesOf(config), now: () => new Date(this.#now()) });
    this.#cards = new ProtocolCards({ homes: this.#homes, now: this.#now });
    this.#reader = new HomeReader({ homes: () => this.#homes, now: this.#now });
    this.#store = new DeviceStore(join(options.dataDir, "devices.json"));
    this.#manager = new DeviceManager({
      store: this.#store,
      secrets: options.secrets,
      dataDir: options.dataDir,
      releasesDir: () => this.#config.releases,
      foundReleases: (dir) => this.#apply({ ...this.#config, releases: dir }),
      cameraFolder: (deviceId) => this.#homes.cameraFolder(deviceId),
      traffic: (deviceId, kind, body) => {
        if (kind === "tx" && !shownRequest(body)) return;
        const text = kind === "tx" ? requestText(body) : kind === "rx" ? replyText(body) : String(body.error);
        this.#traffic.add(deviceId, { at: new Date(this.#now()).toISOString(), kind, text });
      },
      ...(options.manager ? { options: options.manager } : {}),
      listener: {
        changed: () => this.#bump(),
        event: (deviceId, event) => this.#event(deviceId, event),
        added: (deviceId) => {
          this.#home(deviceId);
          this.#hub.reload();
        },
        renamed: (deviceId) => this.#home(deviceId),
        removed: (deviceId) => {
          this.#recent.delete(deviceId);
          this.#homeProblems.delete(deviceId);
          this.#traffic.forget(deviceId);
          this.#hub.reload();
        },
      },
    });
    this.#hub = new SerialHub({
      system: options.serial ?? systemSerial,
      homes: () => this.#homes,
      devices: { list: () => this.#manager.list(), get: (id) => this.#manager.get(id) },
      changed: () => this.#bump(),
      now: this.#now,
    });
    this.#feeds = new CameraFeeds({
      homes: () => this.#homes,
      now: this.#now,
      ...(options.fetch ? { fetch: options.fetch } : {}),
    });
    this.#news = new News({
      file: join(options.dataDir, "cursors.json"),
      events: (deviceId, since) => this.#homes.eventsSince(deviceId, since),
      // The event's own text names the box already; an event without one gets the label in front.
      text: (box, event) => deviceEventText(box.label, event) ?? `${box.label}: ${event.name}`,
      now: this.#now,
    });
    this.#mcp = new McpEndpoint({
      version: options.version,
      rules: DEVICE_RULES,
      root: homedir(),
      ...(options.mcpKeepaliveMs === undefined ? {} : { keepaliveMs: options.mcpKeepaliveMs }),
      tools: servedTools(
        {
          ...this.#manager.access(),
          notes: (deviceId) => this.#homes.notes(deviceId),
          writeNotes: (deviceId, notes) => {
            this.#home(deviceId);
            return this.#homes.writeNotes(deviceId, notes);
          },
          cards: (deviceId) => this.#cards.list(deviceId),
          saveCard: (deviceId, card) => this.#cards.save(this.#home(deviceId), card),
          saveFinding: (deviceId, cardId, finding) =>
            this.#cards.saveFinding(this.#home(deviceId), cardId, finding),
          writeSheet: (deviceId, path, sheets) => {
            this.#home(deviceId);
            return this.#homes.writeSheet(deviceId, path, sheets);
          },
          usb: {
            ports: () => this.#hub.ports(),
            link: (deviceId, port) => {
              this.#home(deviceId);
              this.#hub.link(deviceId, port);
            },
            read: (deviceId, lines, filter) => this.#hub.read(deviceId, lines, filter),
            send: (deviceId, line) => this.#hub.send(deviceId, line),
            reset: (deviceId) => this.#hub.reset(deviceId),
            identify: () => this.#hub.identify(),
            flash: (deviceId, image, offset) => this.#hub.flash(deviceId, image, offset),
            esptool: async () => (await this.#hub.esptool())?.join(" "),
          },
          feeds: {
            list: (deviceId) => this.#feeds.list(deviceId),
            snapshot: (deviceId, camera) => this.#feeds.snapshot(deviceId, camera),
          },
        },
        (tool, summary) => this.#log(`tool ${tool}: ${summary}`),
      ),
    });
  }

  /** Makes every box's home, reads the keys and connects if there is a box. */
  async start(): Promise<void> {
    for (const row of this.#manager.list()) this.#home(row.id);
    this.#hub.reload();
    await this.#manager.start();
    this.#log(
      `boxd ${this.#options.version} (build ${this.#options.build}) serves ${this.#manager.list().length} box(es) on port ${this.#options.port}; data in ${this.#options.dataDir}.`,
    );
  }

  /** Closes the link to the brokers and the serial ports, and writes what is still waiting. */
  stop(): void {
    this.#stopped = true;
    this.#manager.stop();
    this.#hub.stop();
    this.#store.close();
    for (const wake of this.#waiters) wake();
  }

  health(): Health {
    return {
      ok: true,
      name: "boxd",
      version: this.#options.version,
      build: this.#options.build,
      pid: process.pid,
      startedAt: this.#startedAt,
      data: this.#options.dataDir,
      port: this.#options.port,
      problems: [
        ...this.#configProblems,
        ...this.#store.problems,
        ...this.#manager.keyProblems(),
        ...this.#homeProblems.values(),
      ],
    };
  }

  state(): State {
    return {
      rev: this.#rev,
      brokers: this.#manager.brokers(),
      signingKey: this.#manager.signingKey,
      ...(this.#config.releases ? { releasesDir: this.#config.releases } : {}),
      homesDir: this.#homes.root,
      devices: this.#manager.devices().map((device) => this.#shown(device)),
    };
  }

  /** One `/rpc` call: never rejects. */
  async rpc(body: unknown): Promise<{ ok: true; data: unknown } | { ok: false; error: string }> {
    if (typeof body !== "object" || body === null || Array.isArray(body))
      return { ok: false, error: 'The request must be a JSON object with an "op".' };
    const { op, ...args } = body as Args;
    try {
      if (typeof op !== "string") throw new RequestError('The request needs an "op".');
      return { ok: true, data: await this.#run(op, args) };
    } catch (error) {
      if (!(error instanceof RequestError) && !(error instanceof ToolError))
        this.#log(`rpc ${String(op)} failed unexpectedly: ${errorText(error)}`);
      return { ok: false, error: errorText(error) };
    }
  }

  /** The HTTP API. A request with an `Origin` header comes from a web page and is refused. */
  async fetch(request: Request, listener?: Listener): Promise<Response> {
    const url = new URL(request.url);
    if (request.headers.has("origin") || !["127.0.0.1", "localhost", "[::1]"].includes(url.hostname))
      return json({ ok: false, error: "boxd answers local programs only, not web pages." }, 403);
    const route = `${request.method} ${url.pathname}`;
    if (route === "GET /health") {
      // A credential store that was locked, or a key put there since, is found on the next look.
      await this.#manager.retryKeys();
      return json(this.health());
    }
    if (route === "GET /state") {
      const wait = url.searchParams.get("wait");
      if (wait === null) return json(this.state());
      const asked = Number(url.searchParams.get("timeout") ?? LONG_POLL_MS);
      const timeout = Number.isFinite(asked) ? Math.min(Math.max(asked, 0), LONG_POLL_MS) : LONG_POLL_MS;
      listener?.timeout(request, 0);
      return json(await this.#changedSince(Number(wait), timeout, request.signal));
    }
    if (route === "POST /rpc") {
      // A board may take its time (a restore, a scan); the connection waits for it.
      listener?.timeout(request, 0);
      return json(await this.rpc(await request.json().catch(() => undefined)));
    }
    if (route === "POST /stop") {
      this.#log("boxd was asked to stop.");
      setTimeout(() => this.#options.stop(), 20);
      return json({ ok: true });
    }
    if (url.pathname === MCP_PATH) {
      listener?.timeout(request, 0);
      return this.#mcp.handle(request);
    }
    return json({ ok: false, error: `boxd has no ${route}.` }, 404);
  }

  // Inside.

  #bump(): void {
    this.#rev += 1;
    for (const wake of this.#waiters) wake();
  }

  /** The state as soon as its `rev` is no longer `rev`, or after `timeoutMs`. */
  async #changedSince(rev: number, timeoutMs: number, gone: AbortSignal): Promise<State> {
    if (this.#rev === rev && !this.#stopped && !gone.aborted) {
      const { promise, resolve } = Promise.withResolvers<void>();
      const wake = () => resolve();
      const timer = setTimeout(wake, timeoutMs);
      this.#waiters.add(wake);
      gone.addEventListener("abort", wake, { once: true });
      await promise;
      clearTimeout(timer);
      this.#waiters.delete(wake);
      gone.removeEventListener("abort", wake);
    }
    return this.state();
  }

  /** The box's row with its home made and its README up to date; a home that cannot be made is a problem, not an error. */
  #home(deviceId: string): DeviceRow {
    const row = this.#manager.get(deviceId);
    if (!row) throw new RequestError("This box was removed.");
    try {
      this.#homes.ensure(row);
      this.#homeProblems.delete(deviceId);
    } catch (error) {
      this.#homeProblems.set(
        deviceId,
        `The home folder of ${row.label} could not be made under ${this.#homes.root}: ${errorText(error)}`,
      );
    }
    return row;
  }

  #recentOf(deviceId: string): DeviceEvent[] {
    let recent = this.#recent.get(deviceId);
    if (!recent) {
      try {
        recent = this.#homes.events(deviceId, { limit: EVENTS_SHOWN, days: RECENT_DAYS });
      } catch {
        recent = [];
      }
      this.#recent.set(deviceId, recent);
    }
    return recent;
  }

  #shown(device: ManagedDevice): Device {
    const home = this.#homes.pathOf(device.id);
    const port = this.#hub.portOf(device.id);
    return {
      ...device,
      ...(home ? { home } : {}),
      ...(port ? { port } : {}),
      events: this.#recentOf(device.id).map((event) => ({
        name: event.name,
        at: event.at,
        text: deviceEventText(device.label, event) ?? event.name,
      })),
    };
  }

  /** Something a box did: one line of its home's history, and a change a pane shows unless it is a heartbeat. */
  #event(deviceId: string, event: DeviceEvent): void {
    const row = this.#manager.get(deviceId);
    if (!row) return;
    this.#wire(deviceId);
    this.#traffic.add(deviceId, { at: event.at, kind: "event", text: eventText(event) });
    if (event.name !== "heartbeat") {
      const recent = this.#recentOf(deviceId);
      recent.unshift(event);
      recent.length = Math.min(recent.length, EVENTS_SHOWN);
    }
    try {
      this.#homes.event(deviceId, event);
      this.#homes.label(deviceId, event);
      if (event.name === "online") this.#homes.describe(row);
    } catch (error) {
      console.error(`Writing ${event.name} to the home of ${deviceId} failed: ${errorText(error)}`);
    }
    this.#hub.deviceEvent(deviceId, event);
    if (event.name !== "heartbeat") this.#bump();
  }

  /** A box's wire before its first line since this daemon started: the newest events of its home go in first. */
  #wire(deviceId: string): void {
    if (this.#traffic.has(deviceId)) return;
    let older: TrafficLine[] = [];
    try {
      older = this.#homes
        .events(deviceId, { limit: TRAFFIC_SEED, heartbeats: true, days: 2 })
        .reverse()
        .map((event) => ({ at: event.at, kind: "event", text: eventText(event) }));
    } catch {
      // A home that cannot be read has nothing to show.
    }
    this.#traffic.seed(deviceId, older);
  }

  /** Takes new settings into use; the homes are looked for again when their folder changed. */
  #apply(config: Config): void {
    writeConfig(this.#options.dataDir, config);
    this.#config = config;
    this.#configProblems = [];
    const root = homesOf(config);
    if (root !== this.#homes.root) {
      this.#homes = new DeviceHomes({ root, now: () => new Date(this.#now()) });
      this.#cards = new ProtocolCards({ homes: this.#homes, now: this.#now });
      this.#recent.clear();
      for (const row of this.#manager.list()) this.#home(row.id);
      this.#hub.reload();
    }
    this.#bump();
  }

  #box(args: Args): DeviceRow {
    return findDevice(this.#manager.list(), text(args, "box"));
  }

  async #run(op: string, args: Args): Promise<unknown> {
    switch (op) {
      case "list":
        return this.state().devices;
      case "events": {
        const row = this.#box(args);
        const before = optionalText(args, "before");
        const beforeMs = before === undefined ? undefined : Date.parse(before);
        if (beforeMs !== undefined && Number.isNaN(beforeMs))
          throw new RequestError('"before" must be a time like 2026-01-31T12:00:00Z.');
        const events = this.#homes.events(row.id, {
          limit: optionalWhole(args, "limit", 1, EVENTS_MAX) ?? EVENTS_DEFAULT,
          heartbeats: args.heartbeats === true,
          ...(beforeMs === undefined ? {} : { before: beforeMs }),
        });
        return {
          events: events.map((event) => ({
            name: event.name,
            at: event.at,
            text: deviceEventText(row.label, event) ?? event.name,
            data: event.data,
          })),
        };
      }
      case "status":
        return this.#manager.refresh(this.#box(args).id);
      case "classify": {
        const cmd = text(args, "cmd").trim();
        const allowed = isAllowedCommand(cmd);
        return { allowed, readOnly: allowed && isReadOnlyCommand(cmd) };
      }
      case "command": {
        const row = this.#box(args);
        const cmd = text(args, "cmd");
        this.#log(`rpc command ${row.id}: ${cmd.trim()}`);
        return this.#manager.command(row.id, cmd);
      }
      case "request": {
        const row = this.#box(args);
        const message = requestMessage(args.message);
        // Not the whole message: a Wi-Fi request carries a password.
        this.#log(`rpc request ${row.id}: ${message.type}${"op" in message ? ` ${String(message.op)}` : ""}`);
        return this.#manager.request(row.id, message);
      }
      case "camera": {
        const row = this.#box(args);
        const asked = optionalText(args, "resolution");
        const resolution = CAMERA_RESOLUTIONS.find((known) => known === asked);
        if (asked !== undefined && !resolution)
          throw new RequestError(`"resolution" is one of ${CAMERA_RESOLUTIONS.join(", ")}.`);
        const quality = optionalWhole(args, "quality", 4, 63);
        return this.#manager.camera(row.id, {
          ...(resolution ? { resolution } : {}),
          ...(quality === undefined ? {} : { quality }),
        });
      }
      case "add": {
        const id = await this.#manager.add({
          deviceId: text(args, "id"),
          label: text(args, "label"),
          keyHex: text(args, "key").trim(),
        });
        this.#log(`rpc add ${id}`);
        return { id };
      }
      case "generate": {
        const id = optionalText(args, "id");
        const created = await this.#manager.generate({
          label: text(args, "label"),
          ...(id === undefined ? {} : { deviceId: id }),
        });
        this.#log(`rpc generate ${created.id}`);
        return created;
      }
      case "import": {
        const ids = await this.#manager.import(absolutePath(homedir(), text(args, "path")));
        this.#log(`rpc import: ${ids.join(", ")}`);
        return { ids };
      }
      case "rename": {
        const row = this.#box(args);
        const { aliases, board } = args;
        if (aliases !== undefined && !(Array.isArray(aliases) && aliases.every((alias) => typeof alias === "string")))
          throw new RequestError('"aliases" must be a list of names.');
        if (board !== undefined && board !== null && !isBoardKind(board))
          throw new RequestError(`"board" is one of ${BOARD_KINDS.join(", ")}, or null.`);
        const label = optionalText(args, "label");
        this.#manager.rename({
          deviceId: row.id,
          ...(label === undefined ? {} : { label }),
          ...(aliases === undefined ? {} : { aliases }),
          ...(board === undefined ? {} : { board }),
        });
        this.#log(`rpc rename ${row.id}`);
        return this.#shown(this.#manager.device(row));
      }
      case "remove": {
        const row = this.#box(args);
        await this.#manager.remove(row.id);
        this.#log(`rpc remove ${row.id}`);
        return { id: row.id };
      }
      case "releases":
        return { releases: this.#manager.releases(this.#box(args).id) };
      case "firmware": {
        const row = this.#box(args);
        const kind = text(args, "kind");
        if (!FIRMWARE_KINDS.includes(kind)) throw new RequestError(`"kind" is one of ${FIRMWARE_KINDS.join(", ")}.`);
        const version = optionalText(args, "version")?.trim();
        const path = absolutePath(homedir(), text(args, "path").trim());
        await this.#manager.firmware({
          deviceId: row.id,
          kind: kind as FirmwareKind,
          path,
          ...(version ? { version } : {}),
        });
        this.#log(`rpc firmware ${row.id}: ${kind} from ${path}`);
        return { started: true };
      }
      case "firmware_cancel": {
        const row = this.#box(args);
        const cancelled = this.#manager.cancelFirmware(row.id);
        this.#log(`rpc firmware_cancel ${row.id}: ${cancelled ? "cancelled" : "nothing was running"}`);
        return { cancelled };
      }
      case "settings":
        return this.#settings(args);
      case "home": {
        const row = this.#box(args);
        return { ...this.#reader.overview(row.id), cards: this.#cards.list(row.id).map(cardSummary) };
      }
      case "card": {
        const row = this.#box(args);
        const { card, ...report } = this.#cards.report(row, text(args, "id"));
        return { ...cardSummary(card), ...report };
      }
      case "journal":
        return this.#reader.journal(this.#box(args).id, optionalText(args, "day"));
      case "document":
        return this.#reader.document(this.#box(args).id, text(args, "name"));
      case "history":
        return this.#reader.history(this.#box(args).id, optionalWhole(args, "hours", 1, 24 * 14));
      case "traffic": {
        const row = this.#box(args);
        this.#wire(row.id);
        const port = this.#hub.portOf(row.id);
        const serial: TrafficLine[] = this.#hub.read(row.id, TRAFFIC_MAX).map((line) => ({
          at: line.at,
          kind: line.kind === "rx" ? "serial-rx" : line.kind === "tx" ? "serial-tx" : "note",
          text: line.text,
        }));
        return {
          lines: this.#traffic.list(row.id, optionalWhole(args, "limit", 1, TRAFFIC_MAX) ?? TRAFFIC_DEFAULT, serial),
          ...(port ? { port } : {}),
        };
      }
      case "faults":
        return {
          faults: Object.fromEntries(
            Object.entries(FAULTS).map(([code, fault]) => [
              code,
              { title: fault.title, hint: fault.hint, severity: fault.severity },
            ]),
          ),
        };
      case "ports":
        return { ports: await this.#hub.ports() };
      case "link": {
        const row = this.#home(this.#box(args).id);
        const port = optionalText(args, "port")?.trim();
        this.#hub.link(row.id, port || undefined);
        this.#log(`rpc link ${row.id}: ${port || "(none)"}`);
        return port ? { port } : {};
      }
      case "serial_reset": {
        const row = this.#box(args);
        this.#hub.reset(row.id);
        this.#log(`rpc serial_reset ${row.id}`);
        return { reset: true };
      }
      case "news": {
        const cursor = text(args, "cursor").trim();
        if (cursor.length > 100) throw new RequestError("A cursor's name is at most 100 characters.");
        const one = optionalText(args, "box");
        return { lines: this.#news.lines(cursor, one === undefined ? this.#manager.list() : [this.#box(args)]) };
      }
      default:
        throw new RequestError(`boxd has no operation "${op}".`);
    }
  }

  /** Writes `config.json`, applies it and answers what is in use now. An empty path goes back to the default. */
  async #settings(args: Args): Promise<{ homesDir: string; releasesDir?: string; signingKey: boolean }> {
    const next: Config = { ...this.#config };
    const homes = optionalText(args, "homes")?.trim();
    if (homes === "") delete next.homes;
    else if (homes !== undefined) {
      const dir = absolutePath(homedir(), homes);
      try {
        mkdirSync(dir, { recursive: true });
      } catch (error) {
        throw new RequestError(`The folder ${dir} could not be made: ${errorText(error)}`);
      }
      next.homes = dir;
    }
    const releases = optionalText(args, "releases")?.trim();
    if (releases === "") delete next.releases;
    else if (releases !== undefined) {
      const dir = absolutePath(homedir(), releases);
      if (!statSync(dir, { throwIfNoEntry: false })?.isDirectory())
        throw new RequestError(`There is no folder at ${dir}.`);
      next.releases = dir;
    }
    const signingKeyPath = optionalText(args, "signingKeyPath");
    if (signingKeyPath) await this.#manager.importSigningKey(absolutePath(homedir(), signingKeyPath.trim()));
    if (args.removeSigningKey === true) await this.#manager.removeSigningKey();
    if (homes !== undefined || releases !== undefined) {
      this.#apply(next);
      this.#log(`rpc settings: homes ${homesOf(next)}, releases ${next.releases ?? "(none)"}`);
    }
    return {
      homesDir: this.#homes.root,
      ...(this.#config.releases ? { releasesDir: this.#config.releases } : {}),
      signingKey: this.#manager.signingKey,
    };
  }
}
