/**
 * Reading a box's home for the pane, never writing it: what the folder holds (`overview`), a day of its journal
 * as entries (`journal`), its notebook, memory and README as text (`document`), and how its Wi-Fi signal went
 * over the last hours (`history`). Everything is capped, so a home that grew for years still answers at once.
 */
import { closeSync, openSync, readdirSync, readSync, statSync } from "node:fs";
import { join } from "node:path";
import { RequestError } from "./errors.ts";
import { type DeviceHomes, HOME_MARK } from "./homes.ts";

/** The documents of a home a person reads as they are. */
export const HOME_DOCUMENTS = ["NOTES.md", "MEMORY.md", "README.md"] as const;
export type HomeDocument = (typeof HOME_DOCUMENTS)[number];

/** The most of a document, and of a day's journal, that is read. */
const DOCUMENT_BYTES = 256 * 1024;
const JOURNAL_BYTES = 1024 * 1024;
/** How deep the file list goes, and how many entries of one folder it names. */
const FILES_DEPTH = 3;
const FILES_PER_FOLDER = 60;
const PHOTOS_SHOWN = 12;
const PHOTO = /\.(jpe?g|png|webp|gif)$/i;
const DAY_MD = /^(\d{4}-\d{2}-\d{2})\.md$/;
const DAY_JSONL = /^(\d{4}-\d{2}-\d{2})\.jsonl$/;
/** The signal's history: at most this many points, each the mean of its slice of time. */
const HISTORY_POINTS = 96;
const HISTORY_HOURS = 6;
const HISTORY_HOURS_MAX = 24 * 14;

export interface HomeFile {
  /** Relative to the home, with forward slashes. */
  path: string;
  name: string;
  dir: boolean;
  size?: number;
  changedAt?: string;
  children?: HomeFile[];
  /** Entries of this folder the list leaves out. */
  more?: number;
}

export interface HomePhoto {
  path: string;
  name: string;
  size: number;
  at: string;
}

export interface HomeOverview {
  path: string;
  /** The days that have a journal, newest first. */
  journal: string[];
  documents: { name: HomeDocument; size: number; changedAt: string }[];
  /** The newest photos in `camera/`, newest first. */
  photos: HomePhoto[];
  files: HomeFile[];
}

/** One line of a journal entry: a tool call, a message with another agent, an error, or something said on the way. */
export interface JournalStep {
  kind: "tool" | "peer" | "error" | "said";
  time: string;
  name?: string;
  direction?: "in" | "out";
  text: string;
  /** Why a tool call failed. */
  failed?: string;
}

export interface JournalEntry {
  time: string;
  /** What started it: `message`, `check`, `schedule`, … */
  trigger: string;
  prompt: string;
  steps: JournalStep[];
  answer: string;
}

export interface SignalPoint {
  at: string;
  value: number;
}

/** At most `cap` bytes from the start of a file; a line cut by the cap is dropped. */
function readCapped(file: string, cap: number): { text: string; size: number; truncated: boolean } {
  const size = statSync(file).size;
  const length = Math.min(size, cap);
  const buffer = Buffer.alloc(length);
  const fd = openSync(file, "r");
  try {
    readSync(fd, buffer, 0, length, 0);
  } finally {
    closeSync(fd);
  }
  let text = buffer.toString("utf8").replace(/^\uFEFF/, "");
  if (size > cap) text = text.slice(0, Math.max(0, text.lastIndexOf("\n")));
  return { text, size, truncated: size > cap };
}

const TIME = String.raw`(\d{1,2}:\d{2}(?::\d{2})?)`;
const HEADING = new RegExp(`^## ${TIME} · (.*)$`);
// No capture group here: `split` would put what it captured between the sections.
const SECTION = /^(?=## \d{1,2}:\d{2}(?::\d{2})? · )/m;
const TOOL_LINE = new RegExp(String.raw`^- ${TIME} \`([^\`]+)\`\s?(.*)$`);
const PEER_LINE = new RegExp(`^- ${TIME} (from|to) (.+?): (.*)$`);
const ERROR_LINE = new RegExp(`^- ${TIME} error: (.*)$`);

/**
 * A day of a journal as entries, newest first. Each `## HH:MM:SS · trigger` section starts with what was asked;
 * then tool calls (`- HH:MM \`tool\` input`, a `  - failed:` line under a failed one), messages with other
 * agents and errors, one line each; and quotes (`> `) for what the agent said. The last quote is its answer;
 * earlier ones are steps of their own, in their place.
 */
export function parseJournal(text: string): JournalEntry[] {
  const entries: JournalEntry[] = [];
  for (const section of text.replace(/\r/g, "").split(SECTION)) {
    const lines = section.split("\n");
    const head = HEADING.exec(lines[0] ?? "");
    if (!head) continue;
    lines.shift();
    const prompt: string[] = [];
    const items: ({ step: JournalStep } | { quote: string[] })[] = [];
    let quoting = false;
    for (const line of lines) {
      const last = items.at(-1);
      if (line.startsWith(">")) {
        const body = line.replace(/^> ?/, "");
        if (quoting && last && "quote" in last) last.quote.push(body);
        else items.push({ quote: [body] });
        quoting = true;
        continue;
      }
      quoting = false;
      if (!line.trim()) {
        if (items.length === 0) prompt.push("");
        continue;
      }
      const tool = TOOL_LINE.exec(line);
      const peer = tool ? null : PEER_LINE.exec(line);
      const error = tool || peer ? null : ERROR_LINE.exec(line);
      if (tool)
        items.push({ step: { kind: "tool", time: tool[1] ?? "", name: tool[2] ?? "", text: tool[3] ?? "" } });
      else if (peer)
        items.push({
          step: {
            kind: "peer",
            time: peer[1] ?? "",
            name: peer[3] ?? "",
            direction: peer[2] === "from" ? "in" : "out",
            text: peer[4] ?? "",
          },
        });
      else if (error) items.push({ step: { kind: "error", time: error[1] ?? "", text: error[2] ?? "" } });
      else if (/^\s+- /.test(line) && last && "step" in last && last.step.kind === "tool") {
        const note = line.trim().replace(/^- (failed:\s*)?/, "");
        last.step.failed = last.step.failed ? `${last.step.failed}\n${note}` : note;
      } else if (items.length === 0) prompt.push(line);
    }
    const answerAt = items.findLastIndex((item) => "quote" in item);
    let answer = "";
    const steps = items.flatMap((item, i): JournalStep[] => {
      if ("step" in item) return [item.step];
      const said = item.quote.join("\n").trim();
      if (i !== answerAt) return [{ kind: "said", time: "", text: said }];
      answer = said;
      return [];
    });
    entries.push({
      time: head[1] ?? "",
      trigger: (head[2] ?? "").trim() || "message",
      prompt: prompt.join("\n").trim(),
      steps,
      answer,
    });
  }
  return entries.reverse();
}

/** Folders first, then files; day files (`2026-03-01.*`) newest first, everything else by name. */
function inOrder(a: { name: string; dir: boolean }, b: { name: string; dir: boolean }): number {
  if (a.dir !== b.dir) return a.dir ? -1 : 1;
  const days = /^\d{4}-\d{2}-\d{2}/.test(a.name) && /^\d{4}-\d{2}-\d{2}/.test(b.name);
  return days ? b.name.localeCompare(a.name) : a.name.localeCompare(b.name);
}

function listFolder(folder: string, relative: string, depth: number): { files: HomeFile[]; more: number } {
  let entries: { name: string; dir: boolean }[];
  try {
    entries = readdirSync(folder, { withFileTypes: true })
      .filter((entry) => entry.name !== HOME_MARK && (entry.isDirectory() || entry.isFile()))
      .map((entry) => ({ name: entry.name, dir: entry.isDirectory() }));
  } catch {
    return { files: [], more: 0 };
  }
  entries.sort(inOrder);
  const files: HomeFile[] = [];
  for (const entry of entries.slice(0, FILES_PER_FOLDER)) {
    const path = relative ? `${relative}/${entry.name}` : entry.name;
    const stat = statSync(join(folder, entry.name), { throwIfNoEntry: false });
    const file: HomeFile = {
      path,
      name: entry.name,
      dir: entry.dir,
      ...(stat && !entry.dir ? { size: stat.size } : {}),
      ...(stat ? { changedAt: stat.mtime.toISOString() } : {}),
    };
    if (entry.dir && depth < FILES_DEPTH) {
      const inside = listFolder(join(folder, entry.name), path, depth + 1);
      file.children = inside.files;
      if (inside.more > 0) file.more = inside.more;
    }
    files.push(file);
  }
  return { files, more: Math.max(0, entries.length - FILES_PER_FOLDER) };
}

export class HomeReader {
  readonly #homes: () => DeviceHomes;
  readonly #now: () => number;

  constructor(deps: { homes: () => DeviceHomes; now?: () => number }) {
    this.#homes = deps.homes;
    this.#now = deps.now ?? Date.now;
  }

  /** What the home holds: its journal's days, its documents, its newest photos and its files. */
  overview(deviceId: string): HomeOverview {
    const folder = this.#homes().need(deviceId);
    const documents = HOME_DOCUMENTS.flatMap((name) => {
      const stat = statSync(join(folder, name), { throwIfNoEntry: false });
      return stat?.isFile() ? [{ name, size: stat.size, changedAt: stat.mtime.toISOString() }] : [];
    });
    let photos: HomePhoto[] = [];
    try {
      photos = readdirSync(join(folder, "camera"))
        .filter((name) => PHOTO.test(name))
        .flatMap((name) => {
          const path = join(folder, "camera", name);
          const stat = statSync(path, { throwIfNoEntry: false });
          return stat?.isFile() ? [{ path, name, size: stat.size, at: stat.mtime.toISOString() }] : [];
        })
        .sort((a, b) => b.at.localeCompare(a.at) || b.name.localeCompare(a.name))
        .slice(0, PHOTOS_SHOWN);
    } catch {
      // No camera folder: no photos.
    }
    return {
      path: folder,
      journal: this.#journalDays(folder),
      documents,
      photos,
      files: listFolder(folder, "", 1).files,
    };
  }

  #journalDays(folder: string): string[] {
    try {
      return readdirSync(join(folder, "journal"))
        .flatMap((name) => DAY_MD.exec(name)?.[1] ?? [])
        .sort()
        .reverse();
    } catch {
      return [];
    }
  }

  /** A day of the journal (the newest when none is named) as entries, newest first. */
  journal(
    deviceId: string,
    day?: string,
  ): { days: string[]; day?: string; file?: string; entries: JournalEntry[]; truncated: boolean } {
    const folder = this.#homes().need(deviceId);
    const days = this.#journalDays(folder);
    if (day !== undefined && !/^\d{4}-\d{2}-\d{2}$/.test(day))
      throw new RequestError('"day" is a date like 2026-01-31.');
    const shown = day ?? days[0];
    if (!shown || !days.includes(shown)) return { days, entries: [], truncated: false };
    const file = join(folder, "journal", `${shown}.md`);
    const read = readCapped(file, JOURNAL_BYTES);
    return { days, day: shown, file, entries: parseJournal(read.text), truncated: read.truncated };
  }

  /** The notebook, the memory or the README as text; empty when the home has none. */
  document(
    deviceId: string,
    name: string,
  ): { name: HomeDocument; file: string; text: string; changedAt?: string; truncated: boolean } {
    const known = HOME_DOCUMENTS.find((each) => each === name);
    if (!known) throw new RequestError(`"name" is one of ${HOME_DOCUMENTS.join(", ")}.`);
    const file = join(this.#homes().need(deviceId), known);
    const stat = statSync(file, { throwIfNoEntry: false });
    if (!stat?.isFile()) return { name: known, file, text: "", truncated: false };
    const read = readCapped(file, DOCUMENT_BYTES);
    return {
      name: known,
      file,
      text: read.text,
      changedAt: stat.mtime.toISOString(),
      truncated: read.truncated,
    };
  }

  /**
   * The Wi-Fi signal over the last `hours`, oldest first, from every event that carried one (heartbeats too),
   * and how often the box went offline in that time.
   */
  history(deviceId: string, hours = HISTORY_HOURS): { hours: number; signal: SignalPoint[]; drops: number } {
    const span = Math.min(Math.max(hours, 1), HISTORY_HOURS_MAX);
    const folder = this.#homes().pathOf(deviceId);
    if (!folder) return { hours: span, signal: [], drops: 0 };
    const end = this.#now();
    const start = end - span * 3_600_000;
    let files: string[];
    try {
      // A day's file holds that local day: the one before the window's first day may reach into it.
      const first = new Date(start - 86_400_000).toISOString().slice(0, 10);
      files = readdirSync(join(folder, "events"))
        .filter((name) => (DAY_JSONL.exec(name)?.[1] ?? "") >= first)
        .sort();
    } catch {
      return { hours: span, signal: [], drops: 0 };
    }
    const raw: { at: number; value: number }[] = [];
    let drops = 0;
    for (const name of files) {
      let text: string;
      try {
        text = readCapped(join(folder, "events", name), 8 * 1024 * 1024).text;
      } catch {
        continue;
      }
      for (const line of text.split("\n")) {
        const offline = line.includes('"name":"offline"');
        if (!offline && !line.includes('"rssi":')) continue;
        try {
          const event = JSON.parse(line) as { at?: unknown; rssi?: unknown };
          const at = typeof event.at === "string" ? Date.parse(event.at) : Number.NaN;
          if (!(at >= start && at <= end)) continue;
          if (offline) drops += 1;
          else if (typeof event.rssi === "number" && Number.isFinite(event.rssi) && event.rssi < 0)
            raw.push({ at, value: event.rssi });
        } catch {
          // A torn line.
        }
      }
    }
    raw.sort((a, b) => a.at - b.at);
    if (raw.length <= HISTORY_POINTS)
      return {
        hours: span,
        signal: raw.map((point) => ({ at: new Date(point.at).toISOString(), value: point.value })),
        drops,
      };
    const slice = (end - start) / HISTORY_POINTS;
    const signal: SignalPoint[] = [];
    let sum = 0;
    let count = 0;
    let bucket = 0;
    const flush = () => {
      if (count === 0) return;
      signal.push({
        at: new Date(start + (bucket + 0.5) * slice).toISOString(),
        value: Math.round(sum / count),
      });
      sum = 0;
      count = 0;
    };
    for (const point of raw) {
      const at = Math.min(HISTORY_POINTS - 1, Math.floor((point.at - start) / slice));
      if (at !== bucket) {
        flush();
        bucket = at;
      }
      sum += point.value;
      count += 1;
    }
    flush();
    return { hours: span, signal, drops };
  }
}
