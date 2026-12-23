import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DeviceHomes } from "./homes.ts";
import { HomeReader, parseJournal } from "./reading.ts";

const LAB = { id: "fa-0000beef", label: "Lab", aliases: [], board: "rf" };

let root: string;
let now: Date;
let homes: DeviceHomes;
let reader: HomeReader;
let home: string;

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "boxes-reading-"));
  now = new Date(2026, 2, 1, 14, 30, 0);
  homes = new DeviceHomes({ root, now: () => now });
  reader = new HomeReader({ homes: () => homes, now: () => now.getTime() });
  home = homes.ensure(LAB);
});

afterEach(() => rmSync(root, { recursive: true, force: true }));

const JOURNAL = `
## 09:12:40 · message

Why did the bus go quiet?
Look at the last hour.

- 09:12:44 \`device_status\` {"device":"Lab"}
- 09:12:51 \`device_command\` {"cmd":"STM BUS STATUS"}
  - failed: Lab did not answer within 8 s (offline?).
> The bus is armed but nothing answers.

- 09:13:02 from Roof: I see the same frames here.
- 09:13:05 error: the model stopped early

> The outdoor unit is off: no frame since 08:40.
> Power it and I will look again.

## 11:00 · schedule

Daily look.

> Nothing new.
`;

test("a day of the journal reads as entries, newest first, with steps in their place and the last quote as the answer", () => {
  const entries = parseJournal(JOURNAL);
  expect(entries.map((entry) => `${entry.time} ${entry.trigger}`)).toEqual(["11:00 schedule", "09:12:40 message"]);
  expect(entries[0]).toEqual({ time: "11:00", trigger: "schedule", prompt: "Daily look.", steps: [], answer: "Nothing new." });
  const asked = entries[1];
  expect(asked?.prompt).toBe("Why did the bus go quiet?\nLook at the last hour.");
  expect(asked?.answer).toBe("The outdoor unit is off: no frame since 08:40.\nPower it and I will look again.");
  expect(asked?.steps).toEqual([
    { kind: "tool", time: "09:12:44", name: "device_status", text: '{"device":"Lab"}' },
    {
      kind: "tool",
      time: "09:12:51",
      name: "device_command",
      text: '{"cmd":"STM BUS STATUS"}',
      failed: "Lab did not answer within 8 s (offline?).",
    },
    { kind: "said", time: "", text: "The bus is armed but nothing answers." },
    { kind: "peer", time: "09:13:02", name: "Roof", direction: "in", text: "I see the same frames here." },
    { kind: "error", time: "09:13:05", text: "the model stopped early" },
  ]);
  // Text that is no journal has no entries; Windows line ends read the same.
  expect(parseJournal("# Notes\n\nNothing here.")).toEqual([]);
  expect(parseJournal(JOURNAL.replaceAll("\n", "\r\n"))).toEqual(entries);
});

test("the journal of a home: its days newest first, the newest by default, a named day, none without a file", () => {
  expect(reader.journal(LAB.id)).toEqual({ days: [], entries: [], truncated: false });
  mkdirSync(join(home, "journal"));
  writeFileSync(join(home, "journal", "2026-02-27.md"), "## 08:00 · check\n\nAn old day.\n\n> Fine.\n");
  writeFileSync(join(home, "journal", "2026-03-01.md"), JOURNAL);
  writeFileSync(join(home, "journal", "notes.txt"), "not a day");

  const newest = reader.journal(LAB.id);
  expect(newest.days).toEqual(["2026-03-01", "2026-02-27"]);
  expect(newest.day).toBe("2026-03-01");
  expect(newest.file).toBe(join(home, "journal", "2026-03-01.md"));
  expect(newest.entries).toHaveLength(2);

  const older = reader.journal(LAB.id, "2026-02-27");
  expect(older.entries).toEqual([{ time: "08:00", trigger: "check", prompt: "An old day.", steps: [], answer: "Fine." }]);
  expect(reader.journal(LAB.id, "2026-01-01").entries).toEqual([]);
  expect(() => reader.journal(LAB.id, "../../secrets")).toThrow('"day" is a date like 2026-01-31.');
  expect(() => reader.journal("fa-nobody")).toThrow("This box has no home folder yet.");
});

test("documents come as text, empty when the home has none, and only the three a home keeps", () => {
  expect(reader.document(LAB.id, "NOTES.md")).toEqual({
    name: "NOTES.md",
    file: join(home, "NOTES.md"),
    text: "",
    truncated: false,
  });
  writeFileSync(join(home, "NOTES.md"), "\uFEFF# Lab\n\nPin 5 enables the bus.\n");
  const notes = reader.document(LAB.id, "NOTES.md");
  expect(notes.text).toBe("# Lab\n\nPin 5 enables the bus.\n");
  expect(notes.truncated).toBe(false);
  expect(typeof notes.changedAt).toBe("string");
  expect(reader.document(LAB.id, "README.md").text).toStartWith("# Lab\n");
  expect(() => reader.document(LAB.id, ".box/device.json")).toThrow('"name" is one of NOTES.md, README.md.');
  // An agent's own MEMORY.md is a file of the home like any other, not a document the pane shows.
  expect(() => reader.document(LAB.id, "MEMORY.md")).toThrow('"name" is one of NOTES.md, README.md.');

  // A document that outgrew the cap is cut at a line and says so.
  writeFileSync(join(home, "NOTES.md"), `${"a line of notes\n".repeat(20_000)}`);
  const long = reader.document(LAB.id, "NOTES.md");
  expect(long.truncated).toBe(true);
  expect(long.text.length).toBeLessThanOrEqual(256 * 1024);
  expect(long.text.endsWith("a line of notes")).toBe(true);
});

test("the overview names what the home holds: journal days, documents, newest photos, files without the mark folder", () => {
  mkdirSync(join(home, "journal"));
  writeFileSync(join(home, "journal", "2026-03-01.md"), JOURNAL);
  writeFileSync(join(home, "NOTES.md"), "# Lab\n");
  writeFileSync(join(home, "camera", "a.jpg"), "one");
  writeFileSync(join(home, "camera", "b.png"), "three");
  writeFileSync(join(home, "camera", "readme.txt"), "not a photo");
  utimesSync(join(home, "camera", "a.jpg"), new Date(2026, 2, 1, 10), new Date(2026, 2, 1, 10));
  utimesSync(join(home, "camera", "b.png"), new Date(2026, 2, 1, 12), new Date(2026, 2, 1, 12));
  for (const day of ["2026-02-27", "2026-03-01", "2026-02-28"]) writeFileSync(join(home, "events", `${day}.jsonl`), "");
  mkdirSync(join(home, "reports", "deep", "deeper", "deepest"), { recursive: true });
  writeFileSync(join(home, "reports", "deep", "deeper", "deepest", "far.md"), "too far down");

  const overview = reader.overview(LAB.id);
  expect(overview.path).toBe(home);
  expect(overview.journal).toEqual(["2026-03-01"]);
  expect(overview.documents.map((doc) => doc.name)).toEqual(["NOTES.md", "README.md"]);
  expect(overview.photos.map((photo) => [photo.name, photo.size])).toEqual([
    ["b.png", 5],
    ["a.jpg", 3],
  ]);
  expect(overview.photos[0]?.path).toBe(join(home, "camera", "b.png"));

  const names = overview.files.map((file) => file.name);
  expect(names).not.toContain(".box");
  // Folders first, then files.
  expect(names.slice(-2)).toEqual(["NOTES.md", "README.md"]);
  const events = overview.files.find((file) => file.name === "events");
  expect(events?.dir).toBe(true);
  // Day files newest first.
  expect(events?.children?.map((file) => file.name)).toEqual(["2026-03-01.jsonl", "2026-02-28.jsonl", "2026-02-27.jsonl"]);
  expect(events?.children?.[0]).toMatchObject({ path: "events/2026-03-01.jsonl", dir: false, size: 0 });
  // The list stops three folders down.
  const deeper = overview.files.find((file) => file.name === "reports")?.children?.[0]?.children?.[0];
  expect(deeper).toMatchObject({ path: "reports/deep/deeper", dir: true });
  expect(deeper?.children).toBeUndefined();
});

test("a folder with more entries than the list names says how many it leaves out", () => {
  for (let i = 0; i < 75; i++) writeFileSync(join(home, "serial", `line-${String(i).padStart(3, "0")}.log`), "");
  const serial = reader.overview(LAB.id).files.find((file) => file.name === "serial");
  expect(serial?.children).toHaveLength(60);
  expect(serial?.more).toBe(15);
});

test("the signal's history comes from every event that carried one, in the window, with the drops counted", () => {
  const at = (minutesAgo: number) => new Date(now.getTime() - minutesAgo * 60_000).toISOString();
  expect(reader.history(LAB.id)).toEqual({ hours: 6, signal: [], drops: 0 });
  homes.event(LAB.id, { name: "heartbeat", at: at(8 * 60), data: { rssi: -40 } });
  homes.event(LAB.id, { name: "online", at: at(300), data: { rssi: -61, fw: "0.6.5" } });
  homes.event(LAB.id, { name: "heartbeat", at: at(200), data: { rssi: -64 } });
  homes.event(LAB.id, { name: "offline", at: at(150), data: { silentMs: 150_000 } });
  homes.event(LAB.id, { name: "heartbeat", at: at(100), data: { uptime_ms: 5 } });
  homes.event(LAB.id, { name: "heartbeat", at: at(10), data: { rssi: -70 } });

  const six = reader.history(LAB.id);
  expect(six.signal).toEqual([
    { at: at(300), value: -61 },
    { at: at(200), value: -64 },
    { at: at(10), value: -70 },
  ]);
  expect(six.drops).toBe(1);
  expect(reader.history(LAB.id, 1).signal).toEqual([{ at: at(10), value: -70 }]);
  expect(reader.history(LAB.id, 12).signal).toHaveLength(4);
  expect(reader.history("fa-nobody")).toEqual({ hours: 6, signal: [], drops: 0 });
});

test("a long history is thinned to means over even slices of time", () => {
  const start = now.getTime() - 6 * 3_600_000;
  for (let i = 0; i < 600; i++)
    homes.event(LAB.id, {
      name: "heartbeat",
      at: new Date(start + (i + 0.5) * 36_000).toISOString(),
      data: { rssi: i < 300 ? -50 : -80 },
    });
  const { signal } = reader.history(LAB.id);
  expect(signal.length).toBeLessThanOrEqual(96);
  expect(signal.length).toBeGreaterThan(90);
  expect(signal[0]?.value).toBe(-50);
  expect(signal.at(-1)?.value).toBe(-80);
  expect([...signal].sort((a, b) => a.at.localeCompare(b.at))).toEqual(signal);
});
