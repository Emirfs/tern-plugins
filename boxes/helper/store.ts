/**
 * `devices.json`: the boxes (never their keys) and the last outgoing sequence number. Only the daemon writes it,
 * through a temporary file and a rename:
 *
 * `{"version": 1, "lastSeq": n, "devices": [{id, label, aliases, board?, createdAt, online, lastSeenAt?, info?}]}`
 */
import { existsSync, readFileSync, renameSync } from "node:fs";
import { isBoardKind } from "./devices/index.ts";
import { writeAtomic } from "./paths.ts";
import type { DeviceInfo, DeviceRow } from "./types.ts";

/** A sequence number alone is written at most this often: it only has to grow across restarts. */
const SEQ_EVERY_MS = 5_000;

function rowOf(value: unknown): DeviceRow | undefined {
  if (typeof value !== "object" || value === null) return undefined;
  const raw = value as Record<string, unknown>;
  if (typeof raw.id !== "string" || raw.id === "" || typeof raw.label !== "string") return undefined;
  const info = typeof raw.info === "object" && raw.info !== null ? (raw.info as DeviceInfo) : undefined;
  return {
    id: raw.id,
    label: raw.label,
    aliases: Array.isArray(raw.aliases) ? raw.aliases.filter((name) => typeof name === "string") : [],
    ...(isBoardKind(raw.board) ? { board: raw.board } : {}),
    createdAt: typeof raw.createdAt === "string" ? raw.createdAt : new Date().toISOString(),
    online: raw.online === true,
    ...(typeof raw.lastSeenAt === "string" ? { lastSeenAt: raw.lastSeenAt } : {}),
    ...(info ? { info } : {}),
  };
}

export class DeviceStore {
  /** The boxes by id; change a row, then `save()`. */
  readonly rows = new Map<string, DeviceRow>();
  /** What was wrong with the file when it was read. */
  readonly problems: string[] = [];
  readonly #file: string;
  #lastSeq = 0;
  #timer: ReturnType<typeof setTimeout> | undefined;

  constructor(file: string) {
    this.#file = file;
    if (!existsSync(file)) return;
    let parsed: { lastSeq?: unknown; devices?: unknown };
    try {
      parsed = JSON.parse(readFileSync(file, "utf8").replace(/^\uFEFF/, ""));
      if (typeof parsed !== "object" || parsed === null || !Array.isArray(parsed.devices))
        throw new Error("no devices list");
    } catch {
      // Kept aside instead of being written over by the next save.
      const aside = `${file}.unreadable-${Date.now()}`;
      renameSync(file, aside);
      this.problems.push(`devices.json could not be read and was moved to ${aside}; the boxes have to be added again.`);
      return;
    }
    if (typeof parsed.lastSeq === "number") this.#lastSeq = parsed.lastSeq;
    for (const entry of parsed.devices as unknown[]) {
      const row = rowOf(entry);
      if (row && !this.rows.has(row.id)) this.rows.set(row.id, row);
      else this.problems.push("devices.json has an entry without an id and a label, or a second one with the same id; it is ignored.");
    }
  }

  get lastSeq(): number {
    return this.#lastSeq;
  }

  /** Writes the file now. */
  save(): void {
    clearTimeout(this.#timer);
    this.#timer = undefined;
    writeAtomic(
      this.#file,
      `${JSON.stringify({ version: 1, lastSeq: this.#lastSeq, devices: [...this.rows.values()] }, null, 1)}\n`,
    );
  }

  /** Keeps the last outgoing sequence number; it reaches the file within a few seconds or with the next save. */
  seq(lastSeq: number): void {
    this.#lastSeq = lastSeq;
    this.#timer ??= setTimeout(() => this.save(), SEQ_EVERY_MS);
  }

  /** Writes what is still waiting. */
  close(): void {
    if (this.#timer) this.save();
  }
}
