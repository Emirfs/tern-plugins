import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { News } from "./news.ts";
import type { DeviceEvent } from "./types.ts";

const T0 = Date.parse("2026-03-01T08:00:00.000Z");
const MINUTE = 60_000;
const LAB = { id: "fa-1", label: "Lab" };
const ROOF = { id: "fa-2", label: "Roof" };

let dir: string;
let now: number;
let history: (DeviceEvent & { box: string })[];
let news: News;

/** The cursors as a daemon that just started reads them. */
function open(): News {
  return new News({
    file: join(dir, "cursors.json"),
    now: () => now,
    events: (box, since) => history.filter((event) => event.box === box && Date.parse(event.at) > since),
    // As the daemon does: the text names the box once.
    text: (box, event) =>
      `${box.label}: ${event.name === "fault" ? `fault ${JSON.stringify(event.data.fault)}` : `is ${event.name}`}`,
  });
}

/** Something a box did `minutes` after the start; the clock moves a minute past it. */
function happen(minutes: number, name: string, data: Record<string, unknown> = {}, box = LAB): void {
  history.push({ box: box.id, name, at: new Date(T0 + minutes * MINUTE).toISOString(), data });
  now = Math.max(now, T0 + (minutes + 1) * MINUTE);
}

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "boxes-news-"));
  now = T0;
  history = [];
  news = open();
});

afterEach(() => rmSync(dir, { recursive: true, force: true }));

test("a new cursor starts from now and says nothing; an event is told once, oldest first", () => {
  happen(-30, "offline");
  now = T0;
  expect(news.lines("watch", [LAB, ROOF])).toEqual([]);

  happen(2, "usb_host", {}, ROOF);
  happen(1, "online");
  happen(3, "heartbeat");
  happen(4, "sample");
  const lines = news.lines("watch", [LAB, ROOF]);
  expect(lines).toHaveLength(2);
  expect(lines[0]).toMatch(/^Lab: is online \(\d{4}-\d\d-\d\d \d\d:\d\d\)$/);
  expect(lines[1]).toMatch(/^Roof: is usb_host \(/);
  expect(news.lines("watch", [LAB, ROOF])).toEqual([]);

  // A cursor asked about one box keeps the other box's news for later.
  happen(10, "button");
  happen(11, "button", {}, ROOF);
  expect(news.lines("watch", [ROOF])).toHaveLength(1);
  expect(news.lines("watch", [LAB, ROOF])).toEqual([expect.stringMatching(/^Lab: is button/)]);

  // A second cursor starts on its own, from its own first call.
  expect(news.lines("other", [LAB])).toEqual([]);
  happen(20, "button");
  expect(news.lines("other", [LAB])).toHaveLength(1);
  expect(news.lines("watch", [LAB])).toHaveLength(1);
});

test("a repeated offline is held, then told with how many were held, also across a restart", () => {
  news.lines("watch", [LAB]);
  happen(1, "offline");
  expect(news.lines("watch", [LAB])).toEqual([expect.stringMatching(/^Lab: is offline \([^)]*\)$/)]);

  // Twice more within the hour: held.
  happen(11, "offline");
  expect(news.lines("watch", [LAB])).toEqual([]);
  happen(21, "offline");
  expect(news.lines("watch", [LAB])).toEqual([]);

  news = open();
  // Still coming after the hour: told again, with the two that were held. The hold doubles.
  happen(66, "offline");
  expect(news.lines("watch", [LAB])).toEqual([
    expect.stringMatching(/^Lab: is offline \([^)]*\) \(2 more like it since\)$/),
  ]);
  happen(120, "offline");
  happen(180, "offline");
  expect(news.lines("watch", [LAB])).toEqual([]);
  news = open();
  happen(187, "offline");
  expect(news.lines("watch", [LAB])).toEqual([
    expect.stringMatching(/^Lab: is offline \([^)]*\) \(2 more like it since\)$/),
  ]);

  // It stayed away for the hold time (four hours by now): the next one counts as new, and holds for an hour again.
  happen(187 + 241, "offline");
  expect(news.lines("watch", [LAB])).toEqual([expect.stringMatching(/^Lab: is offline \([^)]*\)$/)]);
  happen(187 + 241 + 30, "offline");
  expect(news.lines("watch", [LAB])).toEqual([]);
});

test("any name is a cursor's name, and any id a box's", () => {
  const odd = { id: "constructor", label: "Odd" };
  for (const name of ["constructor", "toString", "__proto__", "hasOwnProperty"]) {
    expect(news.lines(name, [LAB, odd])).toEqual([]);
  }
  happen(1, "offline");
  happen(2, "offline", {}, odd);
  news = open();
  for (const name of ["constructor", "toString", "__proto__", "hasOwnProperty"]) {
    expect(news.lines(name, [LAB, odd])).toEqual([
      expect.stringMatching(/^Lab: is offline/),
      expect.stringMatching(/^Odd: is offline/),
    ]);
    expect(news.lines(name, [LAB, odd])).toEqual([]);
  }
  // Each kept its own place in the file, across a restart.
  news = open();
  happen(10, "button");
  expect(news.lines("__proto__", [LAB, odd])).toHaveLength(1);
  expect(news.lines("unseen", [LAB])).toEqual([]);
  const stored = JSON.parse(readFileSync(join(dir, "cursors.json"), "utf8")) as { cursors: object };
  expect(Object.keys(stored.cursors).sort()).toEqual(["__proto__", "constructor", "hasOwnProperty", "toString", "unseen"]);
});

test("held events are counted the same when the cursor asks late", () => {
  news.lines("watch", [LAB]);
  happen(1, "offline");
  happen(11, "offline");
  happen(21, "offline");
  happen(66, "offline");
  expect(news.lines("watch", [LAB])).toEqual([
    expect.stringMatching(/^Lab: is offline \([^)]*\)$/),
    expect.stringMatching(/^Lab: is offline \([^)]*\) \(2 more like it since\)$/),
  ]);
});

test("online and offline are thinned apart, faults by their code, boxes by themselves; other events never", () => {
  news.lines("watch", [LAB, ROOF]);
  happen(1, "offline");
  happen(2, "online");
  happen(3, "fault", { fault: { code: "F01", active: true } });
  happen(4, "fault", { fault: { code: "F06", active: true } });
  happen(5, "offline", {}, ROOF);
  happen(6, "usb_host");
  expect(news.lines("watch", [LAB, ROOF])).toHaveLength(6);

  happen(11, "offline");
  happen(12, "online");
  happen(13, "fault", { fault: { code: "F01", active: true } });
  happen(14, "usb_host");
  happen(15, "fault", { fault: { code: "F11", active: true } });
  expect(news.lines("watch", [LAB, ROOF])).toEqual([
    expect.stringMatching(/^Lab: is usb_host/),
    expect.stringMatching(/^Lab: fault .*F11/),
  ]);
});
