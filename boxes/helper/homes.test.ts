import { afterEach, beforeEach, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { bytesOf, PROTOCOL_JSON_FORMAT, ProtocolCards } from "./cards.ts";
import { DeviceHomes, dayOf, slugOf } from "./homes.ts";

const LAB = { id: "fa-0000beef", label: "Lab", aliases: ["bench"], board: "rf", info: { firmware: "0.6.5" } };

let root: string;
let now: Date;
let homes: DeviceHomes;

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "boxes-homes-"));
  now = new Date(2026, 2, 1, 14, 30, 0);
  homes = new DeviceHomes({ root, now: () => now });
});

afterEach(() => rmSync(root, { recursive: true, force: true }));

test("folder names come from labels, Turkish letters included", () => {
  expect(slugOf("Office box (RF)")).toBe("office-box-rf");
  expect(slugOf("Işık / Çatı")).toBe("isik-cati");
  expect(slugOf("***")).toBe("");
});

test("a home is made with its folders and README, and found again by id whatever its folder is called", () => {
  const folder = homes.ensure(LAB);
  expect(folder).toBe(join(root, "lab"));
  for (const sub of ["events", "labels", "protocols", "reports", "camera", "serial", "firmware"])
    expect(existsSync(join(folder, sub))).toBe(true);
  const readme = readFileSync(join(folder, "README.md"), "utf8");
  expect(readme).toStartWith("# Lab\n");
  expect(readme).toContain("| Id | `fa-0000beef` |");
  expect(readme).toContain("| Board | RF board |");
  expect(readme).toContain("| Firmware | 0.6.5 |");
  expect(JSON.parse(readFileSync(join(folder, ".box", "device.json"), "utf8"))).toMatchObject({ id: LAB.id });

  // A person renames the folder: the id inside still finds it, and no second home is made.
  renameSync(folder, join(root, "the bench box"));
  const again = new DeviceHomes({ root });
  expect(again.ensure({ ...LAB, label: "Bench" })).toBe(join(root, "the bench box"));
  expect(readdirSync(root)).toEqual(["the bench box"]);
  expect(readFileSync(join(root, "the bench box", "README.md"), "utf8")).toStartWith("# Bench\n");

  // A second box with the same name gets the end of its id.
  expect(again.ensure({ id: "fa-00000002", label: "The bench box", aliases: [] })).toBe(
    join(root, "the-bench-box"),
  );
  expect(again.ensure({ id: "fa-00000003", label: "The bench box", aliases: [] })).toBe(
    join(root, "the-bench-box-00000003"),
  );
});

test("events go to their day's file and are read back newest first", () => {
  const folder = homes.ensure(LAB);
  const at = (hour: number, day = 1) => new Date(2026, 2, day, hour, 0, 0).toISOString();
  homes.event(LAB.id, { name: "online", at: at(9), data: { fw: "0.6.5", rssi: -51 } });
  homes.event(LAB.id, { name: "heartbeat", at: at(10), data: { rssi: -52 } });
  homes.event(LAB.id, { name: "offline", at: at(11), data: { silentMs: 150_000 } });
  homes.event(LAB.id, { name: "online", at: at(8, 2), data: { fw: "0.6.5" } });
  expect(readdirSync(join(folder, "events")).sort()).toEqual(["2026-03-01.jsonl", "2026-03-02.jsonl"]);
  const first = readFileSync(join(folder, "events", "2026-03-01.jsonl"), "utf8").trim().split("\n");
  expect(JSON.parse(first[0] as string)).toEqual({ at: at(9), name: "online", fw: "0.6.5", rssi: -51 });
  // A torn line (a crash while writing) is passed over.
  writeFileSync(join(folder, "events", "2026-03-02.jsonl"), '{"at":"2026', { flag: "a" });

  expect(homes.events(LAB.id, { limit: 10 }).map((event) => [event.name, event.at])).toEqual([
    ["online", at(8, 2)],
    ["offline", at(11)],
    ["online", at(9)],
  ]);
  expect(homes.events(LAB.id, { limit: 10 })[2]?.data).toEqual({ fw: "0.6.5", rssi: -51 });
  expect(homes.events(LAB.id, { limit: 2, heartbeats: true, before: Date.parse(at(11)) }).map((e) => e.name)).toEqual([
    "heartbeat",
    "online",
  ]);
  expect(homes.eventsSince(LAB.id, Date.parse(at(10))).map((event) => [event.name, event.at])).toEqual([
    ["offline", at(11)],
    ["online", at(8, 2)],
  ]);
  expect(homes.events("fa-unknown", { limit: 10 })).toEqual([]);
  expect(dayOf(new Date(2026, 0, 5, 23, 59))).toBe("2026-01-05");
});

test("the event after a torn line is kept", () => {
  const folder = homes.ensure(LAB);
  const at = new Date(2026, 2, 1, 9, 0, 0).toISOString();
  const later = new Date(2026, 2, 1, 9, 5, 0).toISOString();
  // The daemon died in the middle of a line: no newline behind it.
  writeFileSync(join(folder, "events", "2026-03-01.jsonl"), `${JSON.stringify({ at, name: "online" })}\n{"at":"2026-03-01T0`);
  const restarted = new DeviceHomes({ root });
  restarted.event(LAB.id, { name: "offline", at: later, data: { silentMs: 150_000 } });
  restarted.event(LAB.id, { name: "online", at: later, data: {} });
  expect(restarted.events(LAB.id, { limit: 10 }).map((event) => event.name)).toEqual(["online", "offline", "online"]);
  // Only the torn line got a newline: whole lines are not spaced apart.
  expect(readFileSync(join(folder, "events", "2026-03-01.jsonl"), "utf8").split("\n")).toHaveLength(5);
});

test("a quiet box's recent events: heartbeats are passed over, and only the newest days are read when asked", () => {
  const folder = homes.ensure(LAB);
  const noon = (day: number) => new Date(2026, 2, day, 12, 0, 0).toISOString();
  homes.event(LAB.id, { name: "offline", at: noon(1), data: { silentMs: 150_000 } });
  // Something that only looks like a heartbeat from a distance is an event all the same.
  homes.event(LAB.id, { name: "button", at: noon(2), data: { last: { name: "heartbeat" } } });
  for (let day = 3; day <= 20; day++) homes.event(LAB.id, { name: "heartbeat", at: noon(day), data: { rssi: -50 } });
  expect(readdirSync(join(folder, "events"))).toHaveLength(20);

  expect(homes.events(LAB.id, { limit: 20 }).map((event) => event.name)).toEqual(["button", "offline"]);
  expect(homes.events(LAB.id, { limit: 20 })[0]?.data).toEqual({ last: { name: "heartbeat" } });
  expect(homes.events(LAB.id, { limit: 3, heartbeats: true }).map((event) => event.at)).toEqual([noon(20), noon(19), noon(18)]);
  // The state's list looks 14 day files back and no further.
  expect(homes.events(LAB.id, { limit: 20, days: 14 })).toEqual([]);
  expect(homes.events(LAB.id, { limit: 20, days: 19 }).map((event) => event.name)).toEqual(["button"]);
  // News never sees a heartbeat either.
  expect(homes.eventsSince(LAB.id, 0).map((event) => event.name)).toEqual(["offline", "button"]);
  // A heartbeat written by hand in another shape is still left out.
  writeFileSync(join(folder, "events", "2026-03-21.jsonl"), `{ "name": "heartbeat", "at": "${noon(21)}" }\n`);
  expect(homes.events(LAB.id, { limit: 1 }).map((event) => event.name)).toEqual(["button"]);
  expect(homes.eventsSince(LAB.id, 0)).toHaveLength(2);
});

test("a labeling run lands in labels/labels.jsonl once, however often the box sends it", () => {
  const folder = homes.ensure(LAB);
  const run = { n: 4, boot: 12, up_ms: 5000, key: "power", value: "on", fw: "0.8.0", backlog: true };
  homes.label(LAB.id, { name: "label", at: now.toISOString(), data: run });
  homes.label(LAB.id, { name: "label", at: now.toISOString(), data: run });
  new DeviceHomes({ root }).label(LAB.id, { name: "label", at: now.toISOString(), data: { ...run, backlog: false } });
  homes.label(LAB.id, { name: "label", at: now.toISOString(), data: { ...run, n: 5 } });
  homes.label(LAB.id, { name: "online", at: now.toISOString(), data: run });
  const lines = readFileSync(join(folder, "labels", "labels.jsonl"), "utf8").trim().split("\n");
  expect(lines.map((line) => JSON.parse(line).n)).toEqual([4, 5]);
  expect(JSON.parse(lines[0] as string)).toEqual({ at: now.toISOString(), n: 4, boot: 12, up_ms: 5000, key: "power", value: "on" });
});

test("the notebook is NOTES.md with a revision that counts the writes; the port and cameras live beside it", () => {
  const folder = homes.ensure(LAB);
  expect(homes.notes(LAB.id)).toEqual({ text: "", revision: 0 });
  expect(homes.writeNotes(LAB.id, "one")).toBe(1);
  expect(homes.writeNotes(LAB.id, "one")).toBe(1);
  expect(homes.writeNotes(LAB.id, "two")).toBe(2);
  // Edited as a file, it is read as it is.
  writeFileSync(join(folder, "NOTES.md"), "by hand");
  expect(homes.notes(LAB.id)).toEqual({ text: "by hand", revision: 2 });
  expect(() => homes.writeNotes(LAB.id, "x".repeat(200_001))).toThrow("longer than 200000");
  expect(() => homes.writeNotes("fa-unknown", "x")).toThrow("no home folder");

  homes.setUsbPort(LAB.id, "COM8");
  homes.setCameras(LAB.id, [{ name: "Bench", url: "http://192.168.1.60:81/stream", kind: "stream" }]);
  const fresh = new DeviceHomes({ root });
  expect(fresh.usbPort(LAB.id)).toBe("COM8");
  expect(fresh.cameras(LAB.id)).toEqual([{ name: "Bench", url: "http://192.168.1.60:81/stream", kind: "stream" }]);
  expect(fresh.notes(LAB.id).revision).toBe(2);
  fresh.setUsbPort(LAB.id, undefined);
  expect(JSON.parse(readFileSync(join(folder, ".box", "device.json"), "utf8"))).not.toHaveProperty("usbPort");
});

test("sheets stay inside the home", () => {
  const folder = homes.ensure(LAB);
  const sheets = [{ name: "S", rows: [["a"]] }];
  expect(homes.writeSheet(LAB.id, "frames", sheets)).toBe(join(folder, "reports", "frames.xlsx"));
  expect(homes.writeSheet(LAB.id, "protocols/timing.xlsx", sheets)).toBe(join(folder, "protocols", "timing.xlsx"));
  expect(() => homes.writeSheet(LAB.id, "../outside.xlsx", sheets)).toThrow("inside the device's home");
  expect(() => homes.writeSheet(LAB.id, join(root, "outside.xlsx"), sheets)).toThrow("inside the device's home");
  expect(existsSync(join(root, "outside.xlsx"))).toBe(false);
});

test("hex frames split into bytes", () => {
  expect(bytesOf("AA 55 2C")).toEqual(["AA", "55", "2C"]);
  expect(bytesOf("aa552c")).toEqual(["AA", "55", "2C"]);
  expect(bytesOf("0xAA,0x5")).toEqual(["AA", "05"]);
  expect(bytesOf("power on")).toBeUndefined();
});

test("a card is its files in protocols/; a retitled card leaves no old files; rules of evidence hold", () => {
  const folder = join(homes.ensure(LAB), "protocols");
  let clock = Date.parse("2026-03-01T10:00:00.000Z");
  const cards = new ProtocolCards({ homes, now: () => clock });
  const card = cards.save(LAB, { title: "Remote RF", confidence: "guess", examples: ["AA 55 2C"], medium: "rf" });
  expect(card).toMatchObject({ deviceId: LAB.id, title: "Remote RF", updatedAt: "2026-03-01T10:00:00.000Z" });
  const stored = JSON.parse(readFileSync(join(folder, `remote-rf-${card.id}.json`), "utf8"));
  expect(stored).toMatchObject({
    format: PROTOCOL_JSON_FORMAT,
    device: { id: LAB.id, label: "Lab" },
    id: card.id,
    commands: [],
    fields: [],
  });

  clock += 60_000;
  const power = { name: "Power on", meaning: "Turns it on", frame: "AA 55 01", status: "guess" as const };
  cards.saveFinding(LAB, card.id, { command: power });
  cards.saveFinding(LAB, card.id, { field: { byte: "2", name: "Mode", values: "1=cool", status: "guess" } });
  // The same name replaces the finding; verified needs its evidence.
  expect(() => cards.saveFinding(LAB, card.id, { command: { ...power, status: "verified" } })).toThrow(
    "Verified needs evidence",
  );
  const proven = cards.saveFinding(LAB, card.id, {
    command: { ...power, name: " power ON ", status: "verified", evidence: [{ kind: "owner", detail: "it turned on" }] },
  });
  expect(proven.commands).toHaveLength(1);
  expect(proven.fields).toHaveLength(1);
  expect(() => cards.save(LAB, { ...proven, commands: [], confidence: "confirmed" })).toThrow("confirmed only with");
  const confirmed = cards.save(LAB, { id: card.id, title: "Remote RF", confidence: "confirmed", examples: [] });
  expect(confirmed.commands).toHaveLength(1);
  // A guess joining a confirmed card takes it back to partial.
  expect(cards.saveFinding(LAB, card.id, { command: { name: "Off", meaning: "", status: "guess" } }).confidence).toBe(
    "partial",
  );
  expect(() => cards.save(LAB, { id: "nope", title: "x", confidence: "guess", examples: [] })).toThrow(
    "No protocol card nope",
  );

  clock += 60_000;
  cards.save(LAB, { id: card.id, title: "Daikin remote", confidence: "partial", examples: ["AA 55 2C"] });
  expect(readdirSync(folder).sort()).toEqual([
    `daikin-remote-${card.id}.json`,
    `daikin-remote-${card.id}.md`,
    `daikin-remote-${card.id}.xlsx`,
    "protocols.json",
    "protocols.xlsx",
  ]);
  const report = readFileSync(join(folder, `daikin-remote-${card.id}.md`), "utf8");
  expect(report).toContain("# Daikin remote");
  expect(report).toContain("| power ON | Turns it on |  | `AA 55 01` |  | verified | owner: it turned on |");

  // A card written before this plugin carries the earlier format name and reads the same; other JSON is no card.
  writeFileSync(
    join(folder, "bus-0a1b2c3d.json"),
    JSON.stringify({
      format: "vidar.protocol/1",
      device: { id: LAB.id, label: "Lab" },
      id: "0a1b2c3d",
      title: "Bus",
      examples: [],
      commands: [],
      fields: [],
      confidence: "guess",
      updatedAt: "2025-11-02T09:00:00.000Z",
    }),
  );
  writeFileSync(join(folder, "notes.json"), JSON.stringify({ title: "Not a card", commands: [] }));
  writeFileSync(join(folder, "broken.json"), "{");
  const listed = new ProtocolCards({ homes: new DeviceHomes({ root }) }).list(LAB.id);
  expect(listed.map((each) => [each.id, each.title])).toEqual([
    [card.id, "Daikin remote"],
    ["0a1b2c3d", "Bus"],
  ]);
  // Saving the old card again keeps its id and writes the format of today.
  cards.saveFinding(LAB, "0a1b2c3d", { command: { name: "Ping", meaning: "", status: "guess" } });
  expect(JSON.parse(readFileSync(join(folder, "bus-0a1b2c3d.json"), "utf8")).format).toBe(PROTOCOL_JSON_FORMAT);
  expect(JSON.parse(readFileSync(join(folder, "protocols.json"), "utf8")).protocols).toHaveLength(2);
});
