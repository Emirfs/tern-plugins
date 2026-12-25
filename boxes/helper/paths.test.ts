import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { LogFile } from "./log.ts";
import { dataDir, defaultHomes, homesOf, portOf, readConfig, writeConfig } from "./paths.ts";
import { requestMessage } from "./types.ts";

let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "boxes-paths-"));
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

test("the data directory is BOXES_DATA, else Tern's folder for this plugin, never another plugin's", () => {
  const own = join(dir, "plugin-data", "boxes");
  const bots = join(dir, "plugin-data", "bots");
  expect(dataDir({ BOXES_DATA: join(dir, "x"), TERN_PLUGIN_DATA: own })).toBe(join(dir, "x"));
  expect(dataDir({ TERN_PLUGIN_DATA: own })).toBe(own);
  expect(dataDir({ TERN_PLUGIN_DATA: `${own}/` })).toBe(own);
  // Another plugin runs the command line (a wake check): its folder is not ours.
  expect(dataDir({ TERN_PLUGIN_DATA: bots, TERN_CONFIG_DIR: join(dir, "config") })).toBe(
    join(dir, "config", "plugin-data", "boxes"),
  );
  const fallback = dataDir({ TERN_PLUGIN_DATA: bots, LOCALAPPDATA: join(dir, "local"), XDG_STATE_HOME: join(dir, "state") });
  expect(fallback).not.toContain("bots");
  expect(fallback.replaceAll("\\", "/").toLowerCase()).toEndWith("tern/plugin-data/boxes");
  expect(resolve(fallback)).toBe(fallback);
});

test("config.json: what is right applies, what is wrong or unknown is named", () => {
  expect(readConfig(dir)).toEqual({ config: {}, problems: [] });
  writeFileSync(
    join(dir, "config.json"),
    JSON.stringify({ port: 7500, homes: " ~/Boxes ", releases: "", bun: 5, theme: "dark" }),
  );
  const { config, problems } = readConfig(dir);
  expect(config).toEqual({ port: 7500, homes: "~/Boxes" });
  expect(problems).toEqual([
    'config.json has an unknown key "theme" (known: port, homes, releases, bun).',
    'config.json: "releases" must be a path.',
    'config.json: "bun" must be a path.',
  ]);
  expect(homesOf(config)).toBe(join(homedir(), "Boxes"));
  expect(homesOf({})).toBe(defaultHomes());
  expect(portOf(config, {})).toBe(7500);
  expect(portOf(config, { BOXES_PORT: "7600" })).toBe(7600);
  expect(portOf(config, { BOXES_PORT: "nope" })).toBe(7500);
  expect(portOf({}, {})).toBe(7431);

  writeFileSync(join(dir, "config.json"), "{ port: ");
  expect(readConfig(dir).problems).toEqual(["config.json is not JSON; it is ignored until it is fixed."]);
  writeConfig(dir, { homes: join(dir, "homes") });
  expect(readConfig(dir)).toEqual({ config: { homes: join(dir, "homes") }, problems: [] });
  // Written whole: no temporary file stays behind.
  expect(readdirSync(dir)).toEqual(["config.json"]);
});

test("the log keeps its newest lines whole and stays under its limit", () => {
  const file = join(dir, "boxd.log");
  const log = new LogFile(file, 2_000);
  for (let i = 0; i < 200; i++) log.write("line", i, { box: "fa-1" });
  const text = readFileSync(file, "utf8");
  expect(text.length).toBeLessThanOrEqual(2_000);
  const lines = text.trimEnd().split("\n");
  expect(lines.at(-1)).toMatch(/^\d{4}-\d\d-\d\dT[\d:.]+Z line 199 \{ box: 'fa-1' \}$/);
  for (const line of lines) expect(line).toMatch(/^\d{4}-\d\d-\d\dT[\d:.]+Z line \d+ /);
  // A daemon that starts later goes on in the same file.
  new LogFile(file, 2_000).write("again");
  expect(readFileSync(file, "utf8")).toEndWith(" again\n");
  expect(readFileSync(file, "utf8").length).toBeLessThanOrEqual(2_000);
});

test("the log never throws: it shortens in place when it cannot be swapped, and loses a line when it cannot be written", () => {
  const file = join(dir, "boxd.log");
  // The swap through a temporary file is not possible (on Windows: a reader holds the log open).
  mkdirSync(`${file}.${process.pid}.tmp`);
  const log = new LogFile(file, 2_000);
  for (let i = 0; i < 200; i++) log.write("line", i);
  const text = readFileSync(file, "utf8");
  expect(text.length).toBeLessThanOrEqual(2_000);
  expect(text).toEndWith(" line 199\n");
  expect(text.split("\n")[0]).toMatch(/^\d{4}-\d\d-\d\dT[\d:.]+Z line \d+$/);

  // No file can be written where a folder is, or below a file: the line is lost, the caller goes on.
  const nowhere = new LogFile(dir, 2_000);
  expect(() => nowhere.write("lost")).not.toThrow();
  const below = new LogFile(join(file, "inside", "boxd.log"));
  expect(() => below.write("lost")).not.toThrow();
});

test("a typed request is checked before it is sent: known fields kept, others dropped, wrong ones named", () => {
  expect(requestMessage({ type: "wifi", op: "add", ssid: "site", pass: "secret123", extra: 1 })).toEqual({
    type: "wifi",
    op: "add",
    ssid: "site",
    pass: "secret123",
  });
  expect(requestMessage({ type: "arm", op: "move", deg: [5, null, 40], speed: 20 })).toEqual({
    type: "arm",
    op: "move",
    deg: [5, null, 40],
    speed: 20,
  });
  expect(requestMessage({ type: "ota_status" })).toEqual({ type: "ota_status" });
  expect(() => requestMessage({ type: "ota_begin", size: 1 })).toThrow("message.type must be one of display");
  expect(() => requestMessage("STATUS")).toThrow("message.type");
  expect(() => requestMessage({ type: "display", lines: [] })).toThrow("message.lines: needs at least 1 item(s)");
  expect(() => requestMessage({ type: "display", lines: ["a", 5], start: 9 })).toThrow(
    "message.lines[1]: must be text; message.start: must be at most 7",
  );
  expect(() => requestMessage({ type: "stm_watch", op: "board", board: "arm" })).toThrow(
    "message.board: must be one of lg, mhi, toshiba, rf, vmi",
  );
  expect(() => requestMessage({ type: "label", op: "log", limit: 9 })).toThrow("message.limit: must be at most 5");
});
