import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { buildHash } from "./build.ts";
import type { Probe } from "./client.ts";
import { FakeBroker } from "./devices/testing.ts";
import { doctor } from "./doctor.ts";
import { keySecret } from "./manager.ts";
import { memorySecretStore } from "./secrets.ts";
import type { Health } from "./service.ts";

const KEY_HEX = "11".repeat(32);
let dir: string;
let broker: FakeBroker;

beforeEach(async () => {
  dir = mkdtempSync(join(tmpdir(), "boxes-doctor-"));
  broker = await FakeBroker.start();
});
afterEach(async () => {
  await broker.stop();
  rmSync(dir, { recursive: true, force: true });
});

const health = (over: Partial<Health> = {}): Probe => ({
  state: "boxd",
  health: {
    ok: true,
    name: "boxd",
    version: "1.0.0",
    build: buildHash(),
    pid: 4242,
    startedAt: "2026-03-01T08:00:00.000Z",
    data: dir,
    port: 7431,
    problems: [],
    ...over,
  },
});

test("all is well: one line per check, each ok", async () => {
  writeFileSync(
    join(dir, "devices.json"),
    JSON.stringify({ version: 1, lastSeq: 0, devices: [{ id: "fa-1", label: "Lab", aliases: [] }] }),
  );
  const checks = await doctor({
    dataDir: dir,
    port: 7431,
    secrets: memorySecretStore({ [keySecret("fa-1")]: KEY_HEX }),
    probe: async () => health(),
    brokers: [broker.broker],
  });
  expect(checks.map((check) => [check.ok, check.line])).toEqual([
    [true, `bun ${Bun.version}`],
    [true, `data directory ${dir}`],
    [true, "credential store"],
    [true, "port 7431: boxd runs (pid 4242)"],
    [true, `broker 127.0.0.1:${broker.broker.port}`],
    [true, "key of Lab (fa-1)"],
  ]);
});

test("what is wrong is named, and a key is never printed", async () => {
  const down = broker.broker;
  await broker.stop();
  writeFileSync(join(dir, "config.json"), JSON.stringify({ colour: "blue" }));
  writeFileSync(
    join(dir, "devices.json"),
    JSON.stringify({
      devices: [
        { id: "fa-1", label: "Lab" },
        { id: "fa-2", label: "Roof" },
      ],
    }),
  );
  const badKey = "zz".repeat(32);
  const checks = await doctor({
    dataDir: dir,
    port: 7555,
    secrets: memorySecretStore({ [keySecret("fa-2")]: badKey }),
    probe: async (port) => (port === 7555 ? { state: "foreign" } : { state: "none" }),
    brokers: [down],
    brokerMs: 400,
    bunVersion: "1.2.20",
  });
  const failed = checks.filter((check) => !check.ok).map((check) => check.line);
  expect(failed).toHaveLength(6);
  expect(failed[0]).toBe("bun 1.2.20 is older than 1.2.21; update bun.");
  expect(failed[1]).toContain('unknown key "colour"');
  expect(failed[2]).toBe("port 7555 is used by another program.");
  expect(failed[3]).toStartWith(`broker 127.0.0.1:${down.port} cannot be reached`);
  expect(failed[4]).toBe("key of Lab (fa-1) is not in the credential store; import the box again.");
  expect(failed[5]).toBe("key of Roof (fa-2) is not 64 hex characters; import the box again.");
  expect(JSON.stringify(checks)).not.toContain(badKey);
});

test("a daemon of an older build or of another data folder is told apart", async () => {
  const run = (probe: Probe) =>
    doctor({ dataDir: dir, port: 7431, secrets: memorySecretStore(), probe: async () => probe, brokers: [] });
  const stale = await run(health({ build: "0000000000000000", problems: ["The key of Lab (fa-1) is not in the credential store."] }));
  expect(stale.map((check) => [check.ok, check.line]).slice(3)).toEqual([
    [true, "port 7431: boxd runs (pid 4242, an older build: the next ensure replaces it)"],
    [false, "boxd reports: The key of Lab (fa-1) is not in the credential store."],
    [true, "no boxes yet"],
  ]);
  const other = await run(health({ data: join(dir, "elsewhere") }));
  expect(other[3]).toEqual({ ok: false, line: `port 7431 is used by a boxd for ${join(dir, "elsewhere")}.` });
  expect((await run({ state: "none" }))[3]).toEqual({ ok: true, line: "port 7431 is free (boxd is not running)" });
});
