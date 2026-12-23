import { expect, test } from "bun:test";
import { eventText, replyText, requestText, shownRequest, Traffic, TRAFFIC_KEPT } from "./traffic.ts";

test("a request reads as what was typed, and never shows a password", () => {
  expect(requestText({ type: "cmd", cmd: "STM RF STATUS", id: "ab12" })).toBe("STM RF STATUS");
  expect(requestText({ type: "wifi", op: "add", ssid: "work shop", pass: "hunter2", id: "ab12" })).toBe(
    'wifi add ssid="work shop" pass=•••',
  );
  expect(requestText({ type: "display", lines: ["hi", "there"], start: 2, clear: true })).toBe(
    'display lines=["hi","there"] start=2 clear=true',
  );
  expect(requestText({ type: "ota_status" })).toBe("ota_status");
});

test("firmware transfers and photo chunks stay off the wire", () => {
  expect(shownRequest({ type: "cmd" })).toBe(true);
  expect(shownRequest({ type: "wifi", op: "scan" })).toBe(true);
  expect(shownRequest({ type: "cam", op: "snap" })).toBe(true);
  expect(shownRequest({ type: "cam", op: "get" })).toBe(false);
  expect(shownRequest({ type: "ota_data" })).toBe(false);
  expect(shownRequest({})).toBe(false);
});

test("events and replies are one line each, cut when a board says too much", () => {
  expect(eventText({ name: "heartbeat", at: "2026-03-01T10:00:00Z", data: { rssi: -58, stm: { alive: true } } })).toBe(
    'heartbeat rssi=-58 stm={"alive":true}',
  );
  expect(eventText({ name: "offline", at: "2026-03-01T10:00:00Z", data: {} })).toBe("offline");
  expect(replyText({ ok: true, pins: [1, 2] })).toBe('{"ok":true,"pins":[1,2]}');
  const long = replyText({ dump: "x".repeat(2_000) });
  expect(long).toHaveLength(600);
  expect(long.endsWith("…")).toBe(true);
});

test("the wire keeps the newest lines of each box and merges its serial lines by time", () => {
  const traffic = new Traffic();
  expect(traffic.has("a")).toBe(false);
  expect(traffic.list("a", 10)).toEqual([]);
  for (let i = 0; i < TRAFFIC_KEPT + 20; i++)
    traffic.add("a", { at: new Date(1_000_000 + i * 1_000).toISOString(), kind: "event", text: `e${i}` });
  expect(traffic.has("a")).toBe(true);
  const all = traffic.list("a", 1_000);
  expect(all).toHaveLength(TRAFFIC_KEPT);
  expect(all[0]?.text).toBe("e20");
  expect(traffic.list("a", 2).map((line) => line.text)).toEqual([`e${TRAFFIC_KEPT + 18}`, `e${TRAFFIC_KEPT + 19}`]);

  traffic.add("b", { at: "2026-03-01T10:00:02.000Z", kind: "tx", text: "STATUS" });
  traffic.add("b", { at: "2026-03-01T10:00:04.000Z", kind: "rx", text: "{}" });
  const merged = traffic.list("b", 10, [
    { at: "2026-03-01T10:00:03.000Z", kind: "serial-rx", text: "I (812) wifi: connected" },
    { at: "2026-03-01T10:00:01.000Z", kind: "note", text: "Linked to COM8." },
  ]);
  expect(merged.map((line) => line.kind)).toEqual(["note", "tx", "serial-rx", "rx"]);

  // Older lines go in front; what is forgotten is gone.
  traffic.seed("b", [{ at: "2026-03-01T09:00:00.000Z", kind: "event", text: "online" }]);
  expect(traffic.list("b", 10).map((line) => line.text)).toEqual(["online", "STATUS", "{}"]);
  traffic.forget("b");
  expect(traffic.has("b")).toBe(false);
});
