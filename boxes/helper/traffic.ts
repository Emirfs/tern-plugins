/**
 * The wire of each box as the pane's Control view shows it: every event that arrived, every request a person
 * or an agent sent and what the board answered, newest last. Kept in memory only (the home's `events/` and
 * `serial/` are the record); a Wi-Fi password never gets in.
 */
import type { DeviceEvent } from "./types.ts";

export interface TrafficLine {
  at: string;
  /** event: the board said it · tx: sent to the board · rx: its answer · error: no answer, or a refusal. */
  kind: "event" | "tx" | "rx" | "error" | "serial-rx" | "serial-tx" | "note";
  text: string;
}

export const TRAFFIC_KEPT = 400;
const TEXT_CHARS = 600;

/** The request types a person sends; firmware transfers and photo chunks would only bury them. */
const SHOWN_REQUESTS: ReadonlySet<unknown> = new Set([
  "cmd",
  "display",
  "wifi",
  "arm",
  "label",
  "cam",
  "ota_status",
  "stm_bl",
  "stm_watch",
]);
const SECRET_FIELDS: ReadonlySet<string> = new Set(["pass", "password", "key"]);

const cut = (text: string) => (text.length > TEXT_CHARS ? `${text.slice(0, TEXT_CHARS - 1)}…` : text);

/** A value in a few characters: scalars as they are, anything nested as JSON. */
function short(value: unknown): string {
  if (typeof value === "string") return /[\s"=]/.test(value) || value === "" ? JSON.stringify(value) : value;
  if (typeof value === "number" || typeof value === "boolean" || value === null) return String(value);
  return JSON.stringify(value) ?? "";
}

/** Fields as `key=value` words in the order they came. */
function words(data: Record<string, unknown>): string {
  return Object.entries(data)
    .filter(([, value]) => value !== undefined)
    .map(([key, value]) => `${key}=${SECRET_FIELDS.has(key) ? "•••" : short(value)}`)
    .join(" ");
}

/** Whether a request to a board is one the wire shows. */
export function shownRequest(message: { type?: unknown; op?: unknown }): boolean {
  if (!SHOWN_REQUESTS.has(message.type)) return false;
  // A photo travels as hundreds of chunk requests.
  return !(message.type === "cam" && message.op !== "info" && message.op !== "snap");
}

/** A request as it reads on the wire: the command line itself, or the request's type and fields. */
export function requestText(message: Record<string, unknown>): string {
  const { type, id: _id, ...rest } = message;
  if (type === "cmd") return cut(String(rest.cmd ?? ""));
  const { op, ...fields } = rest;
  return cut([String(type), typeof op === "string" ? op : "", words(fields)].filter(Boolean).join(" "));
}

export const replyText = (data: Record<string, unknown>): string => cut(JSON.stringify(data) ?? "");

export const eventText = (event: DeviceEvent): string => cut([event.name, words(event.data)].filter(Boolean).join(" "));

export class Traffic {
  readonly #lines = new Map<string, TrafficLine[]>();

  add(deviceId: string, line: TrafficLine): void {
    let lines = this.#lines.get(deviceId);
    if (!lines) {
      lines = [];
      this.#lines.set(deviceId, lines);
    }
    lines.push(line);
    if (lines.length > TRAFFIC_KEPT) lines.splice(0, lines.length - TRAFFIC_KEPT);
  }

  /** Whether anything was kept for the box since the daemon started. */
  has(deviceId: string): boolean {
    return this.#lines.has(deviceId);
  }

  /** Puts older lines (a home's events from before this daemon started) in front of what was kept. */
  seed(deviceId: string, older: TrafficLine[]): void {
    this.#lines.set(deviceId, [...older, ...(this.#lines.get(deviceId) ?? [])].slice(-TRAFFIC_KEPT));
  }

  /** The newest `limit` lines of the box together with `extra` (its serial port's lines), oldest first. */
  list(deviceId: string, limit: number, extra: TrafficLine[] = []): TrafficLine[] {
    const own = this.#lines.get(deviceId) ?? [];
    const all = extra.length === 0 ? own : [...own, ...extra].sort((a, b) => a.at.localeCompare(b.at));
    return all.slice(-limit);
  }

  forget(deviceId: string): void {
    this.#lines.delete(deviceId);
  }
}
