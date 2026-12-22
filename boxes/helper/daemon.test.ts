import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { probe } from "./client.ts";

let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "boxes-daemon-"));
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

test("a daemon that fails after taking the port gives it back, says why in its log and exits 1", async () => {
  const free = Bun.serve({ port: 0, fetch: () => new Response("") });
  const port = free.port as number;
  await free.stop(true);
  // Where the daemon writes down its place there is a folder: it cannot start. This comes before the
  // credential store is read, so the test touches no real secret.
  mkdirSync(join(dir, "boxd.json"));
  const { TERN_PLUGIN_DATA: _tern, ...env } = process.env;
  const daemon = Bun.spawn([process.execPath, join(import.meta.dir, "daemon.ts")], {
    stdin: "ignore",
    stdout: "ignore",
    stderr: "ignore",
    env: { ...env, BOXES_DATA: dir, BOXES_PORT: String(port) },
  });
  expect(await daemon.exited).toBe(1);
  expect(await probe(port, 500)).toEqual({ state: "none" });
  const log = readFileSync(join(dir, "boxd.log"), "utf8");
  expect(log).toContain("boxd could not start and gave the port back:");
  expect(log.trim().split("\n")).toHaveLength(1);
}, 20_000);
