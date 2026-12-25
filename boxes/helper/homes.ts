/**
 * Device homes: every box has a folder of its own under a root (`~/Documents/Boxes` by default) that holds what
 * is known about it and what it did. The daemon writes who the board is (`README.md`), every board event
 * (`events/<day>.jsonl`), every key labeling run once (`labels/labels.jsonl`), what the board printed on USB
 * (`serial/<day>.log`) and a report, a sheet and a JSON file per protocol card (`protocols/`, see `cards.ts`);
 * agents keep the notebook (`NOTES.md`) and write reports. Each home carries `.box/device.json` with the box's
 * id, so a home is found by id whatever its folder is called, and with what else belongs to the board alone:
 * its serial port, its cameras, the notebook's revision. The home is the only store of a box's history.
 */
import {
  appendFileSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { isAbsolute, join, relative, resolve } from "node:path";
import { RequestError } from "./errors.ts";
import { DEVICE_NOTES_CHARS, type DeviceEvent, type DeviceInfo, type SerialLine } from "./types.ts";
import { type Sheet, writeXlsx } from "./xlsx.ts";

/** The folder inside a home that marks it and names its box. */
export const HOME_MARK = ".box";
/** Folders every home has. */
export const HOME_FOLDERS = ["events", "labels", "protocols", "reports", "camera", "serial", "firmware"];
const DAY_FILE = /^(\d{4}-\d{2}-\d{2})\.jsonl$/;
/** A heartbeat as `event` writes it: told from its text, so a quiet box's many heartbeats are not parsed to be dropped. */
const HEARTBEAT_LINE = /^\{"at":"[^"]*","name":"heartbeat"[,}]/;

/** Whether a file's last byte is something other than a newline: a line torn by a crash while it was written. */
function endsTorn(file: string): boolean {
  let fd: number;
  try {
    fd = openSync(file, "r");
  } catch {
    return false;
  }
  try {
    const { size } = statSync(file);
    const last = Buffer.alloc(1);
    return size > 0 && readSync(fd, last, 0, 1, size - 1) === 1 && last[0] !== 0x0a;
  } finally {
    closeSync(fd);
  }
}

export interface HomeDevice {
  id: string;
  label: string;
  aliases: string[];
  board?: string | undefined;
  info?: DeviceInfo | undefined;
}

/** What each board kind is, in the words the home's README uses. */
export const BOARD_NAMES: Record<string, string> = {
  lg: "Wired bus adapter",
  mhi: "VRF bus adapter A",
  toshiba: "VRF bus adapter B",
  rf: "RF board",
  vmi: "VRF gateway (XYE)",
  arm: "arm and camera",
};

/** A folder name from a label: `Office box (RF)` → `office-box-rf`, `Işık` → `isik`. */
export function slugOf(text: string): string {
  return text
    .replace(/[ıİ]/g, "i")
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 40)
    .replace(/-+$/, "");
}

const pad = (n: number) => String(n).padStart(2, "0");
/** The local day a time falls on: the name of its events file and its serial log. */
export const dayOf = (at: Date) => `${at.getFullYear()}-${pad(at.getMonth() + 1)}-${pad(at.getDate())}`;
const timeOf = (at: Date) => `${pad(at.getHours())}:${pad(at.getMinutes())}:${pad(at.getSeconds())}`;
/** One labeling run, the same however often the box sends it: its number, boot and time since boot. */
const labelKey = (run: Record<string, unknown>) =>
  `${String(run.n)}/${String(run.boot)}/${String(run.up_ms)}`;

/** One line of an events file as the event it was; undefined for a torn or empty line. */
function eventOf(line: string): DeviceEvent | undefined {
  if (!line.trim()) return undefined;
  try {
    const { at, name, ...data } = JSON.parse(line) as Record<string, unknown>;
    return typeof at === "string" && typeof name === "string" ? { name, at, data } : undefined;
  } catch {
    return undefined;
  }
}

export class DeviceHomes {
  readonly root: string;
  readonly #now: () => Date;
  /** Device id → its home, found by `.box/device.json`; filled from the root on first use. */
  #homes: Map<string, string> | undefined;
  /** The last README written per box, so an unchanged one is not written again. */
  readonly #readmes = new Map<string, string>();
  /** The labeling runs already in each home's `labels/labels.jsonl`, read once. */
  readonly #labels = new Map<string, Set<string>>();
  /** The day files this process has appended to: their end is known to be a whole line. */
  readonly #begun = new Set<string>();

  constructor(options: { root: string; now?: () => Date }) {
    this.root = options.root;
    this.#now = options.now ?? (() => new Date());
  }

  #index(): Map<string, string> {
    if (this.#homes) return this.#homes;
    const homes = new Map<string, string>();
    if (existsSync(this.root))
      for (const entry of readdirSync(this.root, { withFileTypes: true })) {
        if (!entry.isDirectory()) continue;
        const folder = join(this.root, entry.name);
        try {
          const { id } = JSON.parse(readFileSync(join(folder, HOME_MARK, "device.json"), "utf8")) as {
            id?: unknown;
          };
          if (typeof id === "string" && !homes.has(id)) homes.set(id, folder);
        } catch {
          // Not a device home.
        }
      }
    this.#homes = homes;
    return homes;
  }

  /** The box's home when it has one already. */
  pathOf(deviceId: string): string | undefined {
    const folder = this.#index().get(deviceId);
    return folder && existsSync(folder) ? folder : undefined;
  }

  /** The box's home, or the error that says it has none. */
  need(deviceId: string): string {
    const folder = this.pathOf(deviceId);
    if (!folder) throw new RequestError("This box has no home folder yet.");
    return folder;
  }

  /** The box's home, made now (named after its label) when it has none; its README is brought up to date. */
  ensure(device: HomeDevice): string {
    let folder = this.pathOf(device.id);
    if (!folder) {
      const base = slugOf(device.label) || slugOf(device.id) || "device";
      const tail = slugOf(device.id).slice(-8);
      const taken = (name: string) => existsSync(join(this.root, name));
      let name = taken(base) ? `${base}-${tail}` : base;
      for (let n = 2; taken(name); n++) name = `${base}-${tail}-${n}`;
      folder = join(this.root, name);
      mkdirSync(join(folder, HOME_MARK), { recursive: true });
      writeFileSync(
        join(folder, HOME_MARK, "device.json"),
        `${JSON.stringify({ id: device.id, createdAt: this.#now().toISOString() }, null, 2)}\n`,
      );
      this.#index().set(device.id, folder);
    }
    for (const sub of HOME_FOLDERS) mkdirSync(join(folder, sub), { recursive: true });
    this.describe(device);
    return folder;
  }

  /** Rewrites `README.md` when what it says about the board changed. */
  describe(device: HomeDevice): void {
    const folder = this.pathOf(device.id);
    if (!folder) return;
    const text = readmeOf(device);
    if (this.#readmes.get(device.id) === text) return;
    this.#readmes.set(device.id, text);
    const file = join(folder, "README.md");
    try {
      if (existsSync(file) && readFileSync(file, "utf8") === text) return;
    } catch {
      // Written below.
    }
    writeFileSync(file, text);
  }

  // The box's history.

  /** Appends a board event to its day's `events/<day>.jsonl`. */
  event(deviceId: string, event: DeviceEvent): void {
    const folder = this.pathOf(deviceId);
    if (!folder) return;
    const line = JSON.stringify({ at: event.at, name: event.name, ...event.data });
    mkdirSync(join(folder, "events"), { recursive: true });
    const file = join(folder, "events", `${dayOf(new Date(event.at))}.jsonl`);
    // A line torn by a crash has no newline behind it: the first line written after it starts on its own.
    const torn = !this.#begun.has(file) && endsTorn(file);
    this.#begun.add(file);
    appendFileSync(file, `${torn ? "\n" : ""}${line}\n`);
  }

  /** The days that have an events file, oldest first. */
  #eventDays(deviceId: string): string[] {
    const folder = this.pathOf(deviceId);
    if (!folder) return [];
    const dir = join(folder, "events");
    try {
      return readdirSync(dir)
        .filter((name) => DAY_FILE.test(name))
        .sort()
        .map((name) => join(dir, name));
    } catch {
      return [];
    }
  }

  /**
   * The box's events read back from its home, newest first: at most `limit`, older than `before` when given,
   * from the newest `days` day files when given (a box quiet for months is not read to its beginning).
   */
  events(
    deviceId: string,
    query: { limit: number; before?: number; heartbeats?: boolean; days?: number },
  ): DeviceEvent[] {
    const out: DeviceEvent[] = [];
    const days = this.#eventDays(deviceId).reverse();
    for (const file of query.days === undefined ? days : days.slice(0, query.days)) {
      const lines = readFileSync(file, "utf8").split("\n");
      for (let i = lines.length - 1; i >= 0; i--) {
        const line = lines[i] ?? "";
        if (!query.heartbeats && HEARTBEAT_LINE.test(line)) continue;
        const event = eventOf(line);
        if (!event || (!query.heartbeats && event.name === "heartbeat")) continue;
        if (query.before !== undefined && !(Date.parse(event.at) < query.before)) continue;
        out.push(event);
        if (out.length >= query.limit) return out;
      }
    }
    return out;
  }

  /**
   * The box's events but heartbeats after a moment (in ms), oldest first. A day's file not written since is
   * not read.
   */
  eventsSince(deviceId: string, since: number): DeviceEvent[] {
    return this.#eventDays(deviceId)
      .filter((file) => (statSync(file, { throwIfNoEntry: false })?.mtimeMs ?? 0) >= since)
      .flatMap((file) => readFileSync(file, "utf8").split("\n"))
      .flatMap((line) => (HEARTBEAT_LINE.test(line) ? [] : (eventOf(line) ?? [])))
      .filter((event) => event.name !== "heartbeat" && Date.parse(event.at) > since)
      .sort((a, b) => Date.parse(a.at) - Date.parse(b.at));
  }

  /**
   * Appends a finished key labeling run (a `label` event, ESP 0.8.0) to `labels/labels.jsonl`, once: a box
   * sends its offline backlog later, and may send a run again when the cloud drops before its ack.
   */
  label(deviceId: string, event: DeviceEvent): void {
    const folder = this.pathOf(deviceId);
    if (!folder || event.name !== "label") return;
    const file = join(folder, "labels", "labels.jsonl");
    let seen = this.#labels.get(deviceId);
    if (!seen) {
      seen = new Set();
      try {
        for (const line of readFileSync(file, "utf8").split("\n")) {
          if (!line.trim()) continue;
          try {
            seen.add(labelKey(JSON.parse(line) as Record<string, unknown>));
          } catch {
            // A torn line: skipped.
          }
        }
      } catch {
        // No labels yet.
      }
      this.#labels.set(deviceId, seen);
    }
    const { fw: _fw, uptime_ms: _uptime, backlog: _backlog, ...run } = event.data;
    const key = labelKey(run);
    if (seen.has(key)) return;
    seen.add(key);
    mkdirSync(join(folder, "labels"), { recursive: true });
    appendFileSync(file, `${JSON.stringify({ at: event.at, ...run })}\n`);
  }

  // What agents keep.

  /** The notebook (`NOTES.md`, which may be edited as a file too) and how often it was written here. */
  notes(deviceId: string): { text: string; revision: number } {
    const folder = this.pathOf(deviceId);
    const revision = this.#meta(deviceId).notesRevision;
    let text = "";
    try {
      if (folder) text = readFileSync(join(folder, "NOTES.md"), "utf8");
    } catch {
      // No notebook yet.
    }
    return { text, revision: typeof revision === "number" ? revision : 0 };
  }

  /** Replaces the notebook; returns its new revision (the same one when nothing changed). */
  writeNotes(deviceId: string, text: string): number {
    const folder = this.need(deviceId);
    if (text.length > DEVICE_NOTES_CHARS)
      throw new RequestError(`The notebook is longer than ${DEVICE_NOTES_CHARS} characters; keep it shorter.`);
    const current = this.notes(deviceId);
    if (current.text === text && current.revision > 0) return current.revision;
    writeFileSync(join(folder, "NOTES.md"), text);
    this.#setMeta(deviceId, { notesRevision: current.revision + 1 });
    return current.revision + 1;
  }

  /** Writes an `.xlsx` inside the home (`reports/` unless the path says where). */
  writeSheet(deviceId: string, path: string, sheets: Sheet[]): string {
    const folder = this.need(deviceId);
    const named = path.toLowerCase().endsWith(".xlsx") ? path : `${path}.xlsx`;
    const target = isAbsolute(named)
      ? resolve(named)
      : resolve(folder, named.includes("/") || named.includes("\\") ? named : join("reports", named));
    const inside = relative(folder, target);
    if (inside.startsWith("..") || isAbsolute(inside))
      throw new RequestError("A sheet goes inside the device's home folder.");
    mkdirSync(resolve(target, ".."), { recursive: true });
    writeFileSync(target, writeXlsx(sheets));
    return target;
  }

  // What the home keeps about the board beyond its files: `.box/device.json`.

  #meta(deviceId: string): Record<string, unknown> {
    const folder = this.pathOf(deviceId);
    if (!folder) return {};
    try {
      return JSON.parse(readFileSync(join(folder, HOME_MARK, "device.json"), "utf8")) as Record<
        string,
        unknown
      >;
    } catch {
      return { id: deviceId };
    }
  }

  #setMeta(deviceId: string, change: Record<string, unknown>): void {
    const folder = this.need(deviceId);
    const next: Record<string, unknown> = { ...this.#meta(deviceId), ...change, id: deviceId };
    for (const [key, value] of Object.entries(next))
      if (value === undefined || value === null) delete next[key];
    mkdirSync(join(folder, HOME_MARK), { recursive: true });
    writeFileSync(join(folder, HOME_MARK, "device.json"), `${JSON.stringify(next, null, 2)}\n`);
  }

  /** The serial port the board is on (`COM8`), as a person or identify linked it. */
  usbPort(deviceId: string): string | undefined {
    const port = this.#meta(deviceId).usbPort;
    return typeof port === "string" && port ? port : undefined;
  }

  setUsbPort(deviceId: string, port: string | undefined): void {
    this.#setMeta(deviceId, { usbPort: port ?? null });
  }

  /** The board's cameras on the network: a name, a stream or snapshot address and which of the two. */
  cameras(deviceId: string): { name: string; url: string; kind?: string }[] {
    const cameras = this.#meta(deviceId).cameras;
    if (!Array.isArray(cameras)) return [];
    return cameras.flatMap((camera) => {
      const { name, url, kind } = (camera ?? {}) as { name?: unknown; url?: unknown; kind?: unknown };
      return typeof name === "string" && typeof url === "string"
        ? [{ name, url, ...(typeof kind === "string" ? { kind } : {}) }]
        : [];
    });
  }

  setCameras(deviceId: string, cameras: { name: string; url: string; kind?: string }[]): void {
    this.#setMeta(deviceId, { cameras: cameras.length > 0 ? cameras : null });
  }

  /** Appends lines the board printed (`<`), sent to it (`>`) or the helper noted (`#`) to today's `serial/<day>.log`. */
  serial(deviceId: string, lines: SerialLine[]): void {
    const folder = this.pathOf(deviceId);
    if (!folder || lines.length === 0) return;
    const mark = { rx: "<", tx: ">", note: "#" } as const;
    const byDay = new Map<string, string[]>();
    for (const line of lines) {
      const at = new Date(line.at);
      const ms = String(at.getMilliseconds()).padStart(3, "0");
      const day = dayOf(at);
      byDay.set(day, [...(byDay.get(day) ?? []), `${timeOf(at)}.${ms} ${mark[line.kind]} ${line.text}`]);
    }
    mkdirSync(join(folder, "serial"), { recursive: true });
    for (const [day, texts] of byDay)
      appendFileSync(join(folder, "serial", `${day}.log`), `${texts.join("\n")}\n`);
  }

  /** Where the board's camera photos go. */
  cameraFolder(deviceId: string): string | undefined {
    const folder = this.pathOf(deviceId);
    return folder ? join(folder, "camera") : undefined;
  }
}

function readmeOf(device: HomeDevice): string {
  const info = device.info;
  const board = device.board ? (BOARD_NAMES[device.board] ?? device.board) : undefined;
  const rows: [string, string | undefined][] = [
    ["Id", `\`${device.id}\``],
    ["Also called", device.aliases.length > 0 ? device.aliases.join(", ") : undefined],
    ["Board", board],
    ["Firmware", info?.firmware],
    ["Wi-Fi", info?.ssid ? `${info.ssid}${info.ip ? `, IP ${info.ip}` : ""}` : undefined],
  ];
  return `# ${device.label}

The home folder of this ESP box. The Boxes plugin for Tern rewrites this file and writes the box's history
below; agents keep NOTES.md and the protocol cards, and anyone may add files.

| | |
| --- | --- |
${rows
  .filter((row): row is [string, string] => Boolean(row[1]))
  .map(([name, value]) => `| ${name} | ${value} |`)
  .join("\n")}

## What is here

| Path | What |
| --- | --- |
| NOTES.md | The notebook: what was learned about this board |
| events/ | One file a day: every board event as it arrived (JSON lines) |
| labels/ | Finished key labeling runs (labels.jsonl) |
| protocols/ | A report, an Excel sheet and a JSON file per decoded protocol; protocols.xlsx lists them |
| reports/ | Write-ups and sheets |
| camera/ | Photos from the board's cameras |
| serial/ | What the board printed on USB |
| firmware/ | Images flashed over USB |
`;
}
