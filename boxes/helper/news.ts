/**
 * `news`: what happened on the boxes since a named cursor last asked, as lines a wake check prints. A line is
 * `<event text> (<local time>)`, where the text names the box; an event that has no text of its own reads
 * `<label>: <event name> (<local time>)`. A new cursor starts from now and reports nothing. Heartbeats,
 * telemetry samples and key labeling runs are never news.
 *
 * A box that drops off Wi-Fi or restarts in a loop sends the same event again and again: the same `online`,
 * `offline` or `fault` (told apart by fault code) of one box is reported once, then held for an hour, then for
 * twice as long each time it is still coming (up to a day), and reported again with how many were held; one
 * that stayed away for the current hold time counts as new. The held events stay in the box's history.
 *
 * `cursors.json` keeps each cursor across restarts:
 * `{"version": 1, "cursors": {"<name>": {"startedAt": ISO, "boxes": {"<id>": {"since": ISO, "repeats":
 * {"offline" | "fault:F01" | …: {"toldAt": ISO, "seenAt": ISO, "holdMs": n, "held": n}}}}}}}`
 */
import { readFileSync } from "node:fs";
import { writeAtomic } from "./paths.ts";
import type { DeviceEvent } from "./types.ts";

/** Events that are never news. */
const QUIET_EVENTS: ReadonlySet<string> = new Set(["heartbeat", "sample", "label"]);
/** Events a box in trouble repeats. */
const REPEATING_EVENTS: ReadonlySet<string> = new Set(["online", "offline", "fault"]);
export const EVENT_REPEAT_MS = 60 * 60_000;
export const EVENT_REPEAT_MAX_MS = 24 * 60 * 60_000;

/** One repeating event of a box: when it was last reported, when it last came, the hold time and how many were held. */
interface Repeat {
  toldAt: string;
  seenAt: string;
  holdMs: number;
  held: number;
}

interface BoxCursor {
  /** The newest event of this box the cursor has seen. */
  since: string;
  /** By `online`, `offline` or `fault:<code>`. */
  repeats: Map<string, Repeat>;
}

/** A cursor; its boxes by id. Maps, because a person names cursors and boxes: `constructor` is a name like any other. */
interface Cursor {
  startedAt: string;
  boxes: Map<string, BoxCursor>;
}

export interface NewsDeps {
  /** `cursors.json`. */
  file: string;
  /** A box's events after a moment (ms), oldest first. */
  events(deviceId: string, since: number): DeviceEvent[];
  /** One event as a line for a person that names the box once, without the time behind. */
  text(box: { id: string; label: string }, event: DeviceEvent): string;
  now?: () => number;
}

const pad = (n: number) => String(n).padStart(2, "0");
const localTime = (at: Date) =>
  `${at.getFullYear()}-${pad(at.getMonth() + 1)}-${pad(at.getDate())} ${pad(at.getHours())}:${pad(at.getMinutes())}`;

const entries = (value: unknown): [string, Record<string, unknown>][] =>
  typeof value === "object" && value !== null
    ? Object.entries(value).filter(
        (entry): entry is [string, Record<string, unknown>] => typeof entry[1] === "object" && entry[1] !== null,
      )
    : [];

/** The cursors of a `cursors.json`; what is not a cursor in it is left out. */
function cursorsOf(stored: unknown): Map<string, Cursor> {
  const cursors = new Map<string, Cursor>();
  for (const [name, cursor] of entries(stored)) {
    if (typeof cursor.startedAt !== "string") continue;
    const boxes = new Map<string, BoxCursor>();
    for (const [id, box] of entries(cursor.boxes))
      if (typeof box.since === "string")
        boxes.set(id, {
          since: box.since,
          repeats: new Map(
            entries(box.repeats).filter(
              (entry): entry is [string, Record<string, unknown> & Repeat] =>
                typeof entry[1].toldAt === "string" &&
                typeof entry[1].seenAt === "string" &&
                typeof entry[1].holdMs === "number" &&
                typeof entry[1].held === "number",
            ),
          ),
        });
    cursors.set(name, { startedAt: cursor.startedAt, boxes });
  }
  return cursors;
}

/**
 * Whether a repeating event is held back; else how many of the same were held since it was last reported.
 * `at` is the event's own time, so asking late gives the same answer as asking at once.
 */
function repeated(
  repeats: Map<string, Repeat>,
  event: DeviceEvent,
  at: number,
): { held: true } | { held: false; before: number } {
  if (!REPEATING_EVENTS.has(event.name)) return { held: false, before: 0 };
  const fault = event.name === "fault" ? event.data.fault : undefined;
  const code = typeof fault === "object" && fault !== null && "code" in fault ? fault.code : undefined;
  const what = typeof code === "string" ? `${event.name}:${code}` : event.name;
  const iso = new Date(at).toISOString();
  const seen = repeats.get(what);
  if (!seen || at - Date.parse(seen.seenAt) >= seen.holdMs) {
    repeats.set(what, { toldAt: iso, seenAt: iso, holdMs: EVENT_REPEAT_MS, held: 0 });
    return { held: false, before: 0 };
  }
  if (at - Date.parse(seen.toldAt) < seen.holdMs) {
    seen.held += 1;
    seen.seenAt = iso;
    return { held: true };
  }
  repeats.set(what, {
    toldAt: iso,
    seenAt: iso,
    holdMs: Math.min(seen.holdMs * 2, EVENT_REPEAT_MAX_MS),
    held: 0,
  });
  return { held: false, before: seen.held };
}

export class News {
  readonly #deps: NewsDeps;
  readonly #now: () => number;
  #cursors = new Map<string, Cursor>();

  constructor(deps: NewsDeps) {
    this.#deps = deps;
    this.#now = deps.now ?? Date.now;
    try {
      const stored = JSON.parse(readFileSync(deps.file, "utf8")) as { cursors?: unknown };
      this.#cursors = cursorsOf(stored.cursors);
    } catch {
      // No cursors yet (or an unreadable file): every cursor starts from now.
    }
  }

  /** The lines for these boxes since the cursor last asked, oldest first; none on a cursor's first call. */
  lines(name: string, boxes: readonly { id: string; label: string }[]): string[] {
    const now = this.#now();
    const cursor = this.#cursors.get(name);
    if (!cursor) {
      this.#cursors.set(name, { startedAt: new Date(now).toISOString(), boxes: new Map() });
      this.#save();
      return [];
    }
    const found: { at: number; line: string }[] = [];
    let changed = false;
    for (const box of boxes) {
      const state = cursor.boxes.get(box.id) ?? { since: cursor.startedAt, repeats: new Map<string, Repeat>() };
      const events = this.#deps.events(box.id, Date.parse(state.since));
      if (events.length === 0) continue;
      changed = true;
      cursor.boxes.set(box.id, state);
      for (const event of events) {
        const at = Date.parse(event.at);
        state.since = event.at;
        if (QUIET_EVENTS.has(event.name)) continue;
        const again = repeated(state.repeats, event, at);
        if (again.held) continue;
        const more = again.before > 0 ? ` (${again.before} more like it since)` : "";
        found.push({ at, line: `${this.#deps.text(box, event)} (${localTime(new Date(at))})${more}` });
      }
      // One that stayed away for its hold time counts as new anyway: nothing to remember.
      for (const [what, repeat] of state.repeats)
        if (now - Date.parse(repeat.seenAt) >= repeat.holdMs) state.repeats.delete(what);
    }
    if (changed) this.#save();
    return found.sort((a, b) => a.at - b.at).map((entry) => entry.line);
  }

  #save(): void {
    const cursors = Object.fromEntries(
      [...this.#cursors].map(([name, cursor]) => [
        name,
        {
          startedAt: cursor.startedAt,
          boxes: Object.fromEntries(
            [...cursor.boxes].map(([id, box]) => [id, { since: box.since, repeats: Object.fromEntries(box.repeats) }]),
          ),
        },
      ]),
    );
    writeAtomic(this.#deps.file, `${JSON.stringify({ version: 1, cursors }, null, 1)}\n`);
  }
}
