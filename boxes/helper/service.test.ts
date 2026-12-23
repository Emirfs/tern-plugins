import { afterEach, beforeEach, expect, spyOn, test } from "bun:test";
import { generateKeyPairSync } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { buildHash } from "./build.ts";
import { BOARDS, publicPem, signManifest } from "./devices/index.ts";
import { FakeBroker, FakeDevice, FakeFieldBox } from "./devices/testing.ts";
import { keySecret } from "./manager.ts";
import { MCP_ROOT_HEADER } from "./mcp.ts";
import { memorySecretStore, type SecretStore } from "./secrets.ts";
import { type Device, type Health, Service, type State } from "./service.ts";

const DEVICE = "fa-0000beef";
const KEY_HEX = "11".repeat(32);
const KEY = Buffer.from(KEY_HEX, "hex");

let dir: string;
let homes: string;
let broker: FakeBroker;
let secrets: SecretStore;
let service: Service;
let server: ReturnType<typeof Bun.serve>;
let boards: FakeDevice[];
let logs: string[];
let stops: number;

/** A daemon over the temporary folder that listens and has not read the credential store yet. */
function open(): void {
  server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: (request, listener) => service.fetch(request, listener) });
  service = new Service({
    dataDir: dir,
    secrets,
    version: "9.9.9",
    build: buildHash(),
    port: server.port as number,
    stop: () => {
      stops += 1;
    },
    log: (line) => logs.push(line),
    // A board is offline after 600 ms of silence here instead of 150 s.
    manager: {
      brokers: [broker.broker],
      offlineAfterMs: 600,
      watchdogMs: 50,
      retryMs: { min: 20, max: 100 },
      updateTiming: { pollMs: 10, rebootTimeoutMs: 3_000, confirmTimeoutMs: 3_000, healthTimeoutMs: 1_000 },
      cameraQuietMs: 100,
    },
    serial: { list: async () => [], open: () => { throw new Error("no ports here"); }, esptool: async () => undefined, run: async () => 1 },
    mcpKeepaliveMs: 20,
  });
}

/** A started daemon; a second call is a restart on the same data. */
async function start(): Promise<void> {
  open();
  await service.start();
}

/** The command line as another process runs it, against this test's daemon unless `env` says otherwise. */
async function cli(args: string[], options: { env?: Record<string, string>; cwd?: string; input?: string } = {}) {
  const { TERN_PLUGIN_DATA: _tern, ...env } = process.env;
  const child = Bun.spawn([process.execPath, join(import.meta.dir, "cli.ts"), ...args], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
    env: { ...env, BOXES_DATA: dir, BOXES_PORT: String(server.port), ...options.env },
    ...(options.cwd ? { cwd: options.cwd } : {}),
  });
  if (options.input) child.stdin.write(options.input);
  child.stdin.end();
  const [out, err, code] = await Promise.all([
    new Response(child.stdout).text(),
    new Response(child.stderr).text(),
    child.exited,
  ]);
  return { out, err, code };
}

/** The answers of an MCP stdio session, by request id. */
const answersOf = (out: string) =>
  new Map(
    out
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((line) => JSON.parse(line) as { id: number; result?: Loose; error?: { code: number; message: string } })
      .map((answer) => [answer.id, answer]),
  );

async function end(): Promise<void> {
  service.stop();
  await server.stop(true);
}

beforeEach(async () => {
  dir = mkdtempSync(join(tmpdir(), "boxes-service-"));
  homes = join(dir, "homes");
  writeFileSync(join(dir, "config.json"), JSON.stringify({ homes }));
  broker = await FakeBroker.start();
  secrets = memorySecretStore();
  boards = [];
  logs = [];
  stops = 0;
  await start();
});

afterEach(async () => {
  for (const board of boards) board.stop();
  await end();
  await broker.stop();
  rmSync(dir, { recursive: true, force: true });
});

const url = (path: string) => `http://127.0.0.1:${server.port}${path}`;
const get = async <T>(path: string) => (await (await fetch(url(path))).json()) as T;

// biome-ignore lint/suspicious/noExplicitAny: answers are parsed JSON, asserted field by field.
type Loose = any;
type Answer = { ok: true; data: Loose } | { ok: false; error: string; data?: undefined };
async function rpc(op: string, args: Record<string, unknown> = {}): Promise<Answer> {
  const response = await fetch(url("/rpc"), { method: "POST", body: JSON.stringify({ op, ...args }) });
  expect(response.status).toBe(200);
  return (await response.json()) as Answer;
}

async function until(check: () => boolean | Promise<boolean>, timeoutMs = 5_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!(await check())) {
    if (Date.now() > deadline) throw new Error("Timed out waiting.");
    await Bun.sleep(10);
  }
}

const box = async (id = DEVICE) => (await get<State>("/state")).devices.find((device) => device.id === id) as Device;

/** A board behind the MQTT fake: the plain one, or one that behaves like the device firmware. */
async function board(id = DEVICE, key: Uint8Array = KEY, fieldBox?: FakeFieldBox): Promise<FakeDevice> {
  const device = new FakeDevice({
    id,
    key,
    broker: broker.broker,
    ...(fieldBox ? { handle: (message, emit) => fieldBox.handle(message, emit) } : {}),
  });
  boards.push(device);
  await device.start();
  return device;
}

/** The box "Lab" added and listened for on the broker. */
async function addLab(): Promise<void> {
  expect(await rpc("add", { id: DEVICE, label: "Lab", key: KEY_HEX })).toEqual({ ok: true, data: { id: DEVICE } });
  await until(() => broker.subscribers(`fieldai/${DEVICE}/up`) === 1);
}

const eventLines = (home: string) =>
  readdirSync(join(home, "events")).flatMap((file) =>
    readFileSync(join(home, "events", file), "utf8").trim().split("\n").filter(Boolean),
  );

test("without boxes nothing connects; a box goes online on its event and offline after the silence", async () => {
  expect(await get<State>("/state")).toMatchObject({ brokers: [], devices: [], signingKey: false, homesDir: homes });
  expect(await rpc("list")).toEqual({ ok: true, data: [] });
  expect(broker.subscribers(`fieldai/${DEVICE}/up`)).toBe(0);
  expect(existsSync(homes)).toBe(false);

  await addLab();
  const added = await box();
  expect(added).toMatchObject({ id: DEVICE, label: "Lab", online: false, faults: [], events: [] });
  expect(added.home).toBe(join(homes, "lab"));

  const device = await board();
  device.event("online");
  await until(async () => (await box()).online);
  const online = await box();
  expect(online.info).toMatchObject({ firmware: "0.6.5", ssid: "test-wifi", rssi: -51 });
  expect(online.events).toHaveLength(1);
  expect(online.events[0]).toMatchObject({ name: "online" });
  expect(online.events[0]?.text).toContain("Lab is online: Wi-Fi test-wifi");
  expect((await get<State>("/state")).brokers).toMatchObject([{ host: "127.0.0.1", state: "connected" }]);

  // The event is one line of the home's day file, and comes back from there.
  const lines = eventLines(added.home as string);
  expect(lines).toHaveLength(1);
  expect(JSON.parse(lines[0] as string)).toMatchObject({ name: "online", fw: "0.6.5", ssid: "test-wifi" });
  const read = await rpc("events", { box: "lab" });
  expect(read.data.events).toHaveLength(1);
  expect(read.data.events[0]).toMatchObject({ name: "online", data: { fw: "0.6.5" }, at: online.events[0]?.at });

  // Heartbeats are kept in the home, but are no event a person reads.
  device.event("heartbeat");
  await until(() => eventLines(added.home as string).length === 2);
  expect((await rpc("events", { box: "lab" })).data.events).toHaveLength(1);
  expect((await rpc("events", { box: "lab", heartbeats: true, limit: 1 })).data.events).toMatchObject([
    { name: "heartbeat" },
  ]);
  expect((await box()).events).toHaveLength(1);

  // Silence: the watchdog takes it offline, once.
  await until(async () => !(await box()).online);
  const offline = await box();
  expect(offline.events.map((event) => event.name)).toEqual(["offline", "online"]);
  expect(offline.events[0]?.text).toContain("Lab is offline");
  await Bun.sleep(200);
  expect(eventLines(added.home as string).filter((line) => line.includes('"offline"'))).toHaveLength(1);

  // A restart reads the same history back from the home.
  await end();
  await start();
  expect((await box()).events.map((event) => event.name)).toEqual(["offline", "online"]);
});

test("rev grows with every change and a waiting GET /state answers when it does", async () => {
  await addLab();
  const before = (await get<State>("/state")).rev;
  const started = Date.now();
  const quiet = await get<State>(`/state?wait=${before}&timeout=80`);
  expect(quiet.rev).toBe(before);
  expect(Date.now() - started).toBeGreaterThanOrEqual(70);

  const waiting = get<State>(`/state?wait=${before}&timeout=20000`);
  await Bun.sleep(30);
  expect(await rpc("rename", { box: DEVICE, label: "Bench" })).toMatchObject({ ok: true, data: { label: "Bench" } });
  const changed = await waiting;
  expect(changed.rev).toBeGreaterThan(before);
  expect(changed.devices[0]?.label).toBe("Bench");
  // A rev from another daemon's life is answered at once.
  expect((await get<State>(`/state?wait=1&timeout=20000`)).rev).toBe(changed.rev);

  const device = await board();
  const atEvent = (await get<State>("/state")).rev;
  const next = get<State>(`/state?wait=${atEvent}`);
  device.event("online");
  expect((await next).rev).toBeGreaterThan(atEvent);
});

test("status, command, classify and request reach the board; a refused line and an unknown box do not", async () => {
  await addLab();
  expect(await rpc("rename", { box: "Lab", board: "mhi", aliases: ["Işık", " ", "bench"] })).toMatchObject({
    ok: true,
    data: { board: "mhi", aliases: ["Işık", "bench"] },
  });
  const stm = new FakeFieldBox({ board: "mhi", id: DEVICE });
  const device = await board(DEVICE, KEY, stm);

  // An alias names it too, Turkish letters folded.
  const status = await rpc("status", { box: "ISIK" });
  expect(status).toMatchObject({ ok: true, data: { esp: { version: "0.6.5" }, stm: { device: "mhi-vrf-stm32" } } });
  expect(typeof status.data.at).toBe("string");
  const shown = await box();
  expect(shown.info).toMatchObject({ firmware: "0.6.5", ssid: "site-wifi" });
  expect((shown.info?.status as { stm: unknown }).stm).toMatchObject({ version: "0.2.9" });
  expect(shown.info).not.toHaveProperty("faults");

  expect(await rpc("command", { box: DEVICE, cmd: " GPIO READ 5 " })).toMatchObject({ ok: true });
  expect(device.received.at(-1)).toMatchObject({ type: "cmd", cmd: "GPIO READ 5" });
  expect(await rpc("classify", { cmd: "GPIO READ 5" })).toEqual({ ok: true, data: { allowed: true, readOnly: true } });
  expect(await rpc("classify", { cmd: "GPIO WRITE 5 1" })).toEqual({
    ok: true,
    data: { allowed: true, readOnly: false },
  });
  expect(await rpc("classify", { cmd: "REBOOT" })).toEqual({ ok: true, data: { allowed: false, readOnly: false } });

  // A line the firmware's list does not have never leaves the daemon.
  const sent = device.received.length;
  const refused = await rpc("command", { box: DEVICE, cmd: "REBOOT" });
  expect(refused).toEqual({ ok: false, error: 'The device does not accept "REBOOT".' });
  expect(device.received).toHaveLength(sent);

  const unknown = await rpc("status", { box: "garage" });
  expect(unknown).toEqual({ ok: false, error: 'No device is called "garage". Devices: Lab.' });
  expect(device.received).toHaveLength(sent);

  expect(await rpc("request", { box: DEVICE, message: { type: "display", lines: ["Şantiye açık"], start: 3 } })).toEqual({
    ok: true,
    data: { ok: true },
  });
  expect(stm.oled[3]).toBe("Santiye acik");
  // A raw firmware message is not one of the requests: it is refused before it reaches the board.
  const raw = await rpc("request", { box: DEVICE, message: { type: "ota_begin" } });
  expect(raw.ok).toBe(false);
  expect(stm.received.some((message) => message.type === "ota_begin")).toBe(false);
  const wrong = await rpc("request", { box: DEVICE, message: { type: "wifi", op: "explode" } });
  expect(wrong).toMatchObject({ ok: false, error: expect.stringContaining("message.op: must be one of list") });

  // Two boxes with one name: the name is refused, the id still works.
  await rpc("generate", { label: "Lab" });
  expect(await rpc("status", { box: "lab" })).toMatchObject({
    ok: false,
    error: expect.stringContaining("names more than one device"),
  });
  expect(await rpc("releases", { box: DEVICE })).toEqual({ ok: true, data: { releases: [] } });
});

test("boxes are added, generated, imported, renamed and removed; a key leaves the daemon only from generate", async () => {
  const answers: unknown[] = [];
  const call = async (op: string, args: Record<string, unknown> = {}) => {
    const answer = await rpc(op, args);
    answers.push(answer);
    return answer;
  };
  await addLab();
  expect(await secrets.get(keySecret(DEVICE))).toBe(KEY_HEX);

  // A wrong key is refused without being repeated.
  const badKey = `${"ab".repeat(31)}zz`;
  expect(await call("add", { id: "fa-2", label: "Bad", key: badKey })).toEqual({
    ok: false,
    error: "A device key is 64 hex characters (32 bytes).",
  });
  expect(await call("add", { id: DEVICE, label: "Again", key: KEY_HEX })).toMatchObject({ ok: false });

  const OTHER = "fa-0000a11e";
  const OTHER_HEX = "33".repeat(32);
  mkdirSync(join(dir, "project", "fw_releases"), { recursive: true });
  const file = join(dir, "project", "devices.json");
  writeFileSync(
    file,
    JSON.stringify({
      [DEVICE]: { key: KEY_HEX, label: "mhi-vrf-gateway", name: "Test device", board: "mhi" },
      [OTHER]: { key: OTHER_HEX, label: "field-arm", name: "Arm" },
    }),
  );
  expect(await call("import", { path: file })).toEqual({ ok: true, data: { ids: [DEVICE, OTHER] } });
  const state = await get<State>("/state");
  expect(state.devices.map((device) => [device.label, device.board, device.aliases])).toEqual([
    ["Arm", "arm", ["field-arm"]],
    ["Test device", "mhi", ["mhi-vrf-gateway"]],
  ]);
  // The releases folder beside the file is taken into use, and written to config.json.
  expect(state.releasesDir).toBe(join(dir, "project", "fw_releases"));
  expect(JSON.parse(readFileSync(join(dir, "config.json"), "utf8"))).toEqual({
    homes,
    releases: join(dir, "project", "fw_releases"),
  });
  expect(await secrets.get(keySecret(OTHER))).toBe(OTHER_HEX);
  // The home keeps its folder when the box is renamed; its README follows.
  expect(readFileSync(join(homes, "lab", "README.md"), "utf8")).toStartWith("# Test device\n");

  const made = await rpc("generate", { label: "New board" });
  expect(made.data.id).toMatch(/^fa-[0-9a-f]{8}$/);
  const newKey = made.data.key as string;
  expect(newKey).toMatch(/^[0-9a-f]{64}$/);
  expect(await secrets.get(keySecret(made.data.id))).toBe(newKey);

  expect(await call("remove", { box: "arm" })).toEqual({ ok: true, data: { id: OTHER } });
  expect(await secrets.get(keySecret(OTHER))).toBeNull();
  expect(existsSync(join(homes, "arm", ".box", "device.json"))).toBe(true);
  expect(await call("remove", { box: OTHER })).toMatchObject({ ok: false });
  answers.push(await call("list"), await get("/state"), await get("/health"));

  // No key in any other answer, in a file of the data folder, in a home or in the log.
  await end();
  const files = readdirSync(dir, { recursive: true, encoding: "utf8" })
    .map((name) => join(dir, name))
    .filter((path) => path !== file && statSync(path).isFile())
    .map((path) => readFileSync(path, "utf8"));
  const everything = [JSON.stringify(answers), ...logs, ...files].join("\n");
  for (const key of [KEY_HEX, OTHER_HEX, newKey, badKey]) expect(everything).not.toContain(key);
  expect(logs.some((line) => line.includes(`rpc generate ${made.data.id}`))).toBe(true);
  expect(JSON.parse(readFileSync(join(dir, "devices.json"), "utf8")).devices.map((row: { id: string }) => row.id).sort()).toEqual(
    [DEVICE, made.data.id].sort(),
  );
  await start();
});

test("a photo lands in the home; firmware runs as a job in the state and can be cancelled", async () => {
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const pem = privateKey.export({ type: "pkcs8", format: "pem" }).toString();
  const releases = join(dir, "releases");
  mkdirSync(releases);
  const target = BOARDS.arm.espTarget;
  const image = new Uint8Array(9_000).map((_, i) => (i * 3) & 0xff);
  writeFileSync(join(releases, `${target}-0.7.0.bin`), image);
  writeFileSync(
    join(releases, `${target}-0.7.0.manifest.json`),
    JSON.stringify(signManifest(pem, target, "0.7.0", image)),
  );
  writeFileSync(join(releases, "other-1.0.0.manifest.json"), JSON.stringify({ target: "esp", version: "1.0.0" }));

  await addLab();
  await rpc("rename", { box: DEVICE, board: "arm" });
  const arm = new FakeFieldBox({ board: "arm", id: DEVICE, dropChunks: [0], publicKeyPem: publicPem(pem), rebootMs: 150 });
  await board(DEVICE, KEY, arm);

  const photo = await rpc("camera", { box: "lab", resolution: "SVGA" });
  expect(photo).toMatchObject({ ok: true, data: { width: 640, height: 480, size: arm.frame.length } });
  expect(photo.data).not.toHaveProperty("dataUrl");
  expect(dirname(photo.data.path)).toBe(join(homes, "lab", "camera"));
  expect(readFileSync(photo.data.path).equals(arm.frame)).toBe(true);
  expect(await rpc("camera", { box: "lab", resolution: "8K" })).toMatchObject({ ok: false });

  // Releases are offered only once the folder is set.
  expect((await rpc("releases", { box: "lab" })).data).toEqual({ releases: [] });
  expect(await rpc("settings", { releases: join(dir, "nowhere") })).toMatchObject({ ok: false });
  expect(await rpc("settings", { releases })).toEqual({
    ok: true,
    data: { homesDir: homes, releasesDir: releases, signingKey: false },
  });
  expect((await rpc("releases", { box: "lab" })).data.releases).toEqual([
    { kind: "esp", target, version: "0.7.0", size: 9_000, path: join(releases, `${target}-0.7.0.bin`) },
  ]);

  expect(await rpc("firmware_cancel", { box: "lab" })).toEqual({ ok: true, data: { cancelled: false } });
  const path = join(releases, `${target}-0.7.0.bin`);
  expect(await rpc("firmware", { box: "lab", kind: "esp", path })).toEqual({ ok: true, data: { started: true } });
  expect((await box()).job).toMatchObject({ kind: "esp", target, version: "0.7.0", state: "running" });
  expect(await rpc("firmware", { box: "lab", kind: "esp", path })).toMatchObject({
    ok: false,
    error: expect.stringContaining("already updating"),
  });
  await until(async () => (await box()).job?.state !== "running");
  expect((await box()).job).toMatchObject({ state: "done", stage: "done" });
  expect(arm.espVersion).toBe("0.7.0");
  expect((await box()).events[0]?.text).toContain("ESP firmware 0.7.0 is installed and confirmed");

  // A second run, stopped on the way: the job ends as failed and says so in the box's history.
  expect(await rpc("firmware", { box: "lab", kind: "esp", path })).toMatchObject({ ok: true });
  expect(await rpc("firmware_cancel", { box: "lab" })).toEqual({ ok: true, data: { cancelled: true } });
  await until(async () => (await box()).job?.state !== "running");
  expect((await box()).job?.state).toBe("failed");
  expect((await rpc("events", { box: "lab", limit: 1 })).data.events[0]).toMatchObject({
    name: "firmware",
    data: { ok: false },
  });

  // The signing key is read once into the credential store; the state only says there is one.
  const keyFile = join(dir, "signing.pem");
  writeFileSync(keyFile, pem);
  expect(await rpc("settings", { signingKeyPath: keyFile })).toMatchObject({ ok: true, data: { signingKey: true } });
  const state = await get<State>("/state");
  expect(state.signingKey).toBe(true);
  expect(JSON.stringify(state)).not.toContain("PRIVATE KEY");
  expect(await rpc("settings", { removeSigningKey: true })).toMatchObject({ ok: true, data: { signingKey: false } });
});

test("settings move the homes folder; boxes get homes there", async () => {
  await addLab();
  const elsewhere = join(dir, "elsewhere");
  expect(await rpc("settings", { homes: elsewhere })).toEqual({
    ok: true,
    data: { homesDir: elsewhere, signingKey: false },
  });
  expect((await box()).home).toBe(join(elsewhere, "lab"));
  expect(JSON.parse(readFileSync(join(dir, "config.json"), "utf8"))).toEqual({ homes: elsewhere });
  // The next daemon starts with it.
  await end();
  await start();
  expect((await get<State>("/state")).homesDir).toBe(elsewhere);
});

test("news over rpc: quiet at first, then each event once", async () => {
  await addLab();
  expect(await rpc("news", { cursor: "watch" })).toEqual({ ok: true, data: { lines: [] } });
  const device = await board();
  device.event("online");
  await until(async () => (await box()).online);
  device.event("heartbeat");
  await Bun.sleep(50);
  const news = await rpc("news", { cursor: "watch" });
  expect(news.data.lines).toHaveLength(1);
  // The box is named once: by the event's own text.
  expect(news.data.lines[0]).toMatch(/^\S+ Lab is online: Wi-Fi test-wifi.* \(\d{4}-\d\d-\d\d \d\d:\d\d\)$/);
  expect(news.data.lines[0].match(/Lab/g)).toHaveLength(1);
  // An event that has no text of its own is told by its name, behind the label.
  device.event("button", { pin: 4 });
  await until(async () => (await box()).events[0]?.name === "button");
  expect((await rpc("news", { cursor: "watch" })).data.lines).toEqual([
    expect.stringMatching(/^Lab: button \(\d{4}-\d\d-\d\d \d\d:\d\d\)$/),
  ]);
  expect(await rpc("news", { cursor: "watch" })).toEqual({ ok: true, data: { lines: [] } });
  // Another cursor has its own place; one for an unknown box is refused.
  expect(await rpc("news", { cursor: "other", box: "lab" })).toEqual({ ok: true, data: { lines: [] } });
  expect(await rpc("news", { cursor: "other", box: "garage" })).toMatchObject({ ok: false });
  expect(await rpc("news", {})).toMatchObject({ ok: false });
  expect(JSON.parse(readFileSync(join(dir, "cursors.json"), "utf8")).cursors).toHaveProperty("watch");
});

/** One JSON-RPC message to the MCP endpoint; a streamed answer is read to its one message. */
async function mcp(message: unknown, headers: Record<string, string> = {}): Promise<Loose> {
  const response = await fetch(url("/mcp"), {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(message),
  });
  const body = await response.text();
  if (!(response.headers.get("content-type") ?? "").includes("text/event-stream")) return JSON.parse(body);
  return {
    stream: body,
    ...JSON.parse(
      body
        .split("\n")
        .filter((line) => line.startsWith("data: "))
        .map((line) => line.slice(6))
        .join(""),
    ),
  };
}

const TOOLS = [
  "device_feed",
  "device_list",
  "device_add",
  "device_status",
  "device_command",
  "device_display",
  "device_wifi",
  "device_label",
  "device_watch",
  "device_arm",
  "device_camera",
  "device_firmware",
  "device_notes",
  "protocol_card",
  "device_sheet",
  "device_serial",
  "device_flash",
];

test("an MCP client shakes hands, lists the tools and reads a box's status over HTTP", async () => {
  await addLab();
  const device = await board();
  const hello = await mcp({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18" } });
  expect(hello.result).toMatchObject({
    protocolVersion: "2025-06-18",
    capabilities: { tools: {} },
    serverInfo: { name: "boxes", version: "9.9.9" },
  });
  expect(hello.result.instructions).toContain("device_add");
  expect(hello.result.instructions).not.toMatch(/vidar|agent_send/i);
  // A notification takes no answer.
  const noted = await fetch(url("/mcp"), {
    method: "POST",
    body: JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
  });
  expect(noted.status).toBe(202);

  const listed = await mcp({ jsonrpc: "2.0", id: 2, method: "tools/list" });
  expect(listed.result.tools.map((tool: { name: string }) => tool.name)).toEqual(TOOLS);
  for (const tool of listed.result.tools) {
    expect(tool.inputSchema.type).toBe("object");
    expect(tool.description).not.toMatch(/vidar|approval/i);
  }

  // A client that takes a stream gets one, kept alive while the board is asked.
  const status = await mcp(
    { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "device_status", arguments: { device: "lab" } } },
    { accept: "application/json, text/event-stream" },
  );
  expect(status.stream).toContain("event: message");
  expect(status.result.isError).toBe(false);
  const told = JSON.parse(status.result.content[0].text);
  expect(told).toMatchObject({ device: DEVICE, esp: { device: "field-ai-esp" }, stm32: { device: "field-ai-stm32" } });
  expect(device.received.map((message) => message.cmd)).toEqual(["STATUS", "STM STATUS"]);
  expect(logs).toContain(`tool device_status: Status of Lab (${DEVICE})`);

  // Without a stream the same call is plain JSON; a call that cannot work is an error result, not a failure.
  const plain = await mcp({
    jsonrpc: "2.0",
    id: 4,
    method: "tools/call",
    params: { name: "device_command", arguments: { cmd: "REBOOT" } },
  });
  expect(plain.result).toMatchObject({ isError: true });
  expect(plain.result.content[0].text).toContain('does not accept "REBOOT"');
  expect(await mcp({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "device_goal" } })).toMatchObject({
    error: { code: -32_602 },
  });
});

test("the tools keep the notebook, cards and sheets in the box's home", async () => {
  await addLab();
  const call = async (name: string, args: Record<string, unknown>, headers: Record<string, string> = {}) => {
    const answer = await mcp({ jsonrpc: "2.0", id: 9, method: "tools/call", params: { name, arguments: args } }, headers);
    return { ok: !answer.result.isError, text: answer.result.content[0].text as string };
  };
  expect(await call("device_notes", { op: "read" })).toEqual({ ok: true, text: "The notebook is empty (revision 0)." });
  expect(await call("device_notes", { op: "write", text: "# Lab\nPin 5 is the relay." })).toEqual({
    ok: true,
    text: "Notebook saved (revision 1).",
  });
  expect(readFileSync(join(homes, "lab", "NOTES.md"), "utf8")).toBe("# Lab\nPin 5 is the relay.");
  expect((await call("device_notes", { op: "read" })).text).toContain("Pin 5 is the relay.");

  const saved = await call("protocol_card", {
    op: "save",
    card: { title: "Remote RF", confidence: "guess", medium: "rf", examples: ["AA 55 2C"] },
  });
  expect(saved.ok).toBe(true);
  const card = JSON.parse(saved.text) as { id: string };
  const unproven = await call("protocol_card", {
    op: "command",
    id: card.id,
    command: { name: "Power on", meaning: "Turns the unit on", status: "verified" },
  });
  expect(unproven).toMatchObject({ ok: false, text: expect.stringContaining("Verified needs evidence") });
  const malformed = await call("protocol_card", { op: "command", id: card.id, command: { name: "", status: "sure" } });
  expect(malformed.ok).toBe(false);
  expect(malformed.text).toContain("command.name: must not be empty");
  expect(malformed.text).toContain("command.meaning: is required");
  expect(malformed.text).toContain("command.status: must be one of guess, verified");
  expect(
    await call("protocol_card", {
      op: "command",
      id: card.id,
      command: { name: "Power on", meaning: "Turns the unit on", frame: "AA 55 01", status: "guess" },
    }),
  ).toEqual({ ok: true, text: `Saved to card ${card.id}: 1 commands, 0 fields, guess.` });
  // The card is its JSON file in the home; a daemon started later reads it from there.
  await end();
  await start();
  const cards = JSON.parse((await call("protocol_card", { op: "list" })).text);
  expect(cards).toMatchObject([{ id: card.id, title: "Remote RF", deviceId: DEVICE, commands: [{ name: "Power on" }] }]);
  expect(readdirSync(join(homes, "lab", "protocols")).sort()).toEqual([
    "protocols.json",
    "protocols.xlsx",
    `remote-rf-${card.id}.json`,
    `remote-rf-${card.id}.md`,
    `remote-rf-${card.id}.xlsx`,
  ]);

  const sheet = await call("device_sheet", { path: "frames", sheets: [{ name: "Frames", rows: [["#", "Hex"], [1, "AA"]] }] });
  expect(sheet).toEqual({ ok: true, text: `Written to ${join(homes, "lab", "reports", "frames.xlsx")}.` });
  expect(await call("device_sheet", { path: "../../out.xlsx", sheets: [{ name: "S", rows: [] }] })).toMatchObject({
    ok: false,
    text: "A sheet goes inside the device's home folder.",
  });

  // A relative path starts where the calling agent works, as the stdio bridge names it (encoded: a folder's
  // name may hold letters a header cannot).
  const project = join(dir, "şantiye ışık");
  mkdirSync(project);
  writeFileSync(join(project, "devices.json"), JSON.stringify({ "fa-2": { key: "22".repeat(32), name: "Two" } }));
  const imported = await call("device_add", { op: "import", path: "." }, { [MCP_ROOT_HEADER]: encodeURIComponent(project) });
  expect(imported.ok).toBe(true);
  expect(JSON.parse(imported.text).file).toBe(join(project, "devices.json"));
  // A header that is no encoded path falls back to the daemon's own root instead of failing the call.
  const odd = await call("device_add", { op: "import", path: join(project, "devices.json") }, { [MCP_ROOT_HEADER]: "%E0%A4%A" });
  expect(odd.ok).toBe(true);
  expect(JSON.parse(imported.text).added).toMatchObject([{ id: "fa-2", label: "Two" }]);
  expect(imported.text).not.toContain("22".repeat(32));
  expect(await call("device_feed", { op: "list", device: "two" })).toMatchObject({ ok: true, text: expect.stringContaining("No camera") });
});

test("the stdio bridge passes MCP messages to the daemon, also from a folder with non-Latin letters", async () => {
  await addLab();
  await board();
  // The agent works in a folder whose name no HTTP header can carry as it is.
  const project = join(dir, "şantiye ışık");
  mkdirSync(project);
  writeFileSync(join(project, "devices.json"), JSON.stringify({ "fa-2": { key: "22".repeat(32), name: "Two" } }));
  const lines = [
    { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {} } },
    { jsonrpc: "2.0", method: "notifications/initialized" },
    { jsonrpc: "2.0", id: 2, method: "tools/list" },
    { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "device_status", arguments: { device: "lab" } } },
    { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "device_add", arguments: { op: "import", path: "." } } },
  ];
  const { out, err, code } = await cli(["mcp"], {
    cwd: project,
    input: `${lines.map((line) => JSON.stringify(line)).join("\n")}\n`,
  });
  expect(err).toBe("");
  expect(code).toBe(0);
  const answers = answersOf(out);
  expect([...answers.keys()].sort()).toEqual([1, 2, 3, 4]);
  expect(answers.get(1)?.result).toMatchObject({ protocolVersion: "2025-06-18", serverInfo: { name: "boxes" } });
  expect(answers.get(2)?.result.tools.map((tool: { name: string }) => tool.name)).toEqual(TOOLS);
  expect(answers.get(3)?.result.isError).toBe(false);
  expect(JSON.parse(answers.get(3)?.result.content[0].text)).toMatchObject({
    device: DEVICE,
    esp: { device: "field-ai-esp" },
  });
  // The relative path was resolved in that folder.
  expect(answers.get(4)?.result.isError).toBe(false);
  expect(JSON.parse(answers.get(4)?.result.content[0].text)).toMatchObject({
    file: join(project, "devices.json"),
    added: [{ id: "fa-2", label: "Two" }],
  });
}, 20_000);

test("the stdio bridge answers every request, also when the daemon goes away in the middle of a call", async () => {
  // A daemon that passes for this data directory's, answers the handshake and ends a tool call's stream
  // before its answer, as one that stops in the middle of the call does.
  let calls = 0;
  const dying: ReturnType<typeof Bun.serve> = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: async (request): Promise<Response> => {
      if (new URL(request.url).pathname === "/health")
        return Response.json({ ...(await get<Health>("/health")), port: dying.port as number } satisfies Health);
      const message = (await request.json()) as { id: number; method: string };
      if (message.method !== "tools/call")
        return Response.json({ jsonrpc: "2.0", id: message.id, result: { protocolVersion: "2025-06-18" } });
      calls += 1;
      return new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(new TextEncoder().encode(": working\n\n"));
            setTimeout(() => controller.close(), 30);
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  try {
    const lines = [
      { jsonrpc: "2.0", id: 1, method: "initialize", params: {} },
      { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "device_command", arguments: { cmd: "GPIO WRITE 5 1" } } },
      { jsonrpc: "2.0", id: 3, method: "ping" },
    ];
    const { out, err, code } = await cli(["mcp"], {
      env: { BOXES_PORT: String(dying.port) },
      input: `${lines.map((line) => JSON.stringify(line)).join("\n")}\n`,
    });
    expect(err).toBe("");
    expect(code).toBe(0);
    const answers = answersOf(out);
    expect([...answers.keys()].sort()).toEqual([1, 2, 3]);
    expect(answers.get(2)?.error).toMatchObject({ code: -32_000 });
    expect(answers.get(2)?.error?.message).toStartWith("The boxes daemon did not answer:");
    expect(answers.get(3)?.result).toBeDefined();
    // The call the daemon had taken was not sent a second time: a board must not do a thing twice.
    expect(calls).toBe(1);
  } finally {
    await dying.stop(true);
  }
}, 20_000);

test("stop and health leave another data directory's daemon alone", async () => {
  const other = join(dir, "another-data");
  const health = await cli(["health"], { env: { BOXES_DATA: other } });
  expect(health).toMatchObject({ code: 1, out: "" });
  expect(health.err).toContain(`is used by a boxd for ${dir}, not for ${other}`);
  const stop = await cli(["stop"], { env: { BOXES_DATA: other } });
  expect(stop).toMatchObject({ code: 1, out: "" });
  expect(stop.err).toContain("it was left alone");
  expect(stops).toBe(0);
  expect((await fetch(url("/health"))).status).toBe(200);
  // Its own directory's daemon is the one it reports.
  const own = await cli(["health"]);
  expect(own.code).toBe(0);
  expect(JSON.parse(own.out)).toMatchObject({ name: "boxd", data: dir, port: server.port as number });
}, 20_000);

test("a web page is refused; health names the daemon; stop is asked for once", async () => {
  for (const [path, method] of [["/health", "GET"], ["/state", "GET"], ["/rpc", "POST"], ["/mcp", "POST"], ["/stop", "POST"]] as const) {
    const refused = await fetch(url(path), { method, headers: { origin: "https://example.com" }, ...(method === "POST" ? { body: "{}" } : {}) });
    expect(refused.status).toBe(403);
  }
  expect(stops).toBe(0);
  expect(await get<Health>("/health")).toEqual({
    ok: true,
    name: "boxd",
    version: "9.9.9",
    build: buildHash(),
    pid: process.pid,
    startedAt: expect.any(String),
    data: dir,
    port: server.port as number,
    problems: [],
  });
  expect((await fetch(url("/nothing"))).status).toBe(404);
  expect(await rpc("fly")).toEqual({ ok: false, error: 'boxd has no operation "fly".' });
  const bad = await fetch(url("/rpc"), { method: "POST", body: "not json" });
  expect(await bad.json()).toMatchObject({ ok: false });

  expect(await (await fetch(url("/stop"), { method: "POST" })).json()).toEqual({ ok: true });
  await until(() => stops === 1);
});

test("what is wrong with the files is told in health: an unknown setting, a box without its key", async () => {
  await addLab();
  await end();
  writeFileSync(join(dir, "config.json"), JSON.stringify({ homes, colour: "blue", port: "many" }));
  await secrets.delete(keySecret(DEVICE));
  await start();
  const health = await get<Health>("/health");
  expect(health.problems).toHaveLength(3);
  expect(health.problems[0]).toContain('unknown key "colour"');
  expect(health.problems[1]).toContain('"port" must be a whole number');
  expect(health.problems[2]).toStartWith(`No key for Lab (${DEVICE}) in the credential store`);
  // The settings that are right still apply.
  expect((await get<State>("/state")).homesDir).toBe(homes);
  expect(broker.subscribers(`fieldai/${DEVICE}/up`)).toBe(0);

  // The key is put into the store while the daemon runs: the next look at its health finds it.
  await secrets.set(keySecret(DEVICE), KEY_HEX);
  expect((await get<Health>("/health")).problems).toHaveLength(2);
  await until(() => broker.subscribers(`fieldai/${DEVICE}/up`) === 1);
});

test("a key not read yet is not a missing key; a store that cannot be read says why and is tried again", async () => {
  await addLab();
  await end();
  const real = secrets;
  const asked = Promise.withResolvers<void>();
  let failure: string | undefined = "The keychain is locked.";
  secrets = {
    ...real,
    get: async (name) => {
      await asked.promise;
      if (failure) throw new Error(failure);
      return real.get(name);
    },
  };
  open();
  const logged = spyOn(console, "error").mockImplementation(() => {});
  const starting = service.start();
  // The daemon answers while the store is still being asked: nothing is called missing yet.
  expect((await get<Health>("/health")).problems).toEqual([]);
  asked.resolve();
  await starting;
  await get<Health>("/health");
  // Said once in the log, however often the store is tried.
  expect(logged.mock.calls).toEqual([["The credential store could not be read: The keychain is locked."]]);
  logged.mockRestore();
  expect((await get<Health>("/health")).problems).toEqual(["The credential store could not be read: The keychain is locked."]);
  expect(broker.subscribers(`fieldai/${DEVICE}/up`)).toBe(0);

  // The store opens: the next ensure (a look at the health) reads the key and the box is listened for.
  failure = undefined;
  expect((await get<Health>("/health")).problems).toEqual([]);
  await until(() => broker.subscribers(`fieldai/${DEVICE}/up`) === 1);
  const device = await board();
  device.event("online");
  await until(async () => (await box()).online);
});

test("the pane reads a box's wire, its home and what its faults mean", async () => {
  await addLab();
  const fieldBox = new FakeFieldBox({ board: "mhi", id: DEVICE });
  const device = await board(DEVICE, KEY, fieldBox);
  device.event("online");
  await until(async () => (await box()).online);
  const home = (await box()).home as string;

  // The wire: the event as it arrived, what was sent and what came back, in that order; no password.
  expect(await rpc("command", { box: "Lab", cmd: "GPIO READ 5" })).toMatchObject({ ok: true });
  await rpc("request", { box: "Lab", message: { type: "wifi", op: "add", ssid: "workshop", pass: "hunter2" } });
  const wire = await rpc("traffic", { box: "Lab" });
  const lines = wire.data.lines as { kind: string; text: string; at: string }[];
  expect(lines.map((line) => line.kind).slice(0, 3)).toEqual(["event", "tx", "rx"]);
  expect(lines[0]?.text).toStartWith("online ");
  expect(lines[1]?.text).toBe("GPIO READ 5");
  expect(lines[3]?.text).toBe("wifi add ssid=workshop pass=•••");
  expect(JSON.stringify(lines)).not.toContain("hunter2");
  expect(wire.data).not.toHaveProperty("port");
  expect((await rpc("traffic", { box: "Lab", limit: 1 })).data.lines).toHaveLength(1);

  // A daemon that starts again shows the newest events of the home until the board speaks.
  await end();
  await start();
  const seeded = (await rpc("traffic", { box: "Lab" })).data.lines as { kind: string; text: string }[];
  expect(seeded).toHaveLength(1);
  expect(seeded[0]).toMatchObject({ kind: "event" });
  expect(seeded[0]?.text).toStartWith("online ");

  // The home: its overview with the cards, a card as its report, a day of the journal, a document, the signal.
  mkdirSync(join(home, "journal"), { recursive: true });
  writeFileSync(join(home, "journal", "2026-03-01.md"), "## 09:00 · message\n\nHello.\n\n> Hi.\n");
  writeFileSync(join(home, "NOTES.md"), "# Lab\n\nPin 5 is the bus enable.\n");
  writeFileSync(
    join(home, "protocols", "bus-ab12cd34.json"),
    JSON.stringify({
      format: "boxes.protocol/1",
      id: "ab12cd34",
      title: "Bus",
      medium: "bus",
      examples: ["AA 55 01"],
      commands: [
        { name: "on", meaning: "Turns the unit on", status: "verified", evidence: [{ kind: "owner", detail: "it turned on" }] },
        { name: "off", meaning: "Turns the unit off", status: "guess" },
      ],
      confidence: "partial",
      updatedAt: "2026-03-01T10:00:00.000Z",
    }),
  );
  const overview = await rpc("home", { box: "Lab" });
  expect(overview.data).toMatchObject({
    path: home,
    journal: ["2026-03-01"],
    cards: [{ id: "ab12cd34", title: "Bus", medium: "bus", confidence: "partial", commands: 2, verified: 1, fields: 0, examples: 1 }],
  });
  expect(overview.data.documents.map((doc: { name: string }) => doc.name)).toEqual(["NOTES.md", "README.md"]);
  const card = await rpc("card", { box: "Lab", id: "ab12cd34" });
  expect(card.data.markdown).toStartWith("# Bus\n");
  expect(card.data.markdown).toContain("| on | Turns the unit on |");
  expect(card.data.json).toBe(join(home, "protocols", "bus-ab12cd34.json"));
  expect(card.data).not.toHaveProperty("file");
  expect(await rpc("card", { box: "Lab", id: "nope" })).toEqual({ ok: false, error: "No protocol card nope on this device." });
  expect((await rpc("journal", { box: "Lab" })).data).toMatchObject({
    day: "2026-03-01",
    entries: [{ time: "09:00", trigger: "message", prompt: "Hello.", answer: "Hi." }],
  });
  expect((await rpc("document", { box: "Lab", name: "NOTES.md" })).data.text).toContain("Pin 5 is the bus enable.");
  expect(await rpc("document", { box: "Lab", name: "devices.json" })).toMatchObject({ ok: false });
  const history = await rpc("history", { box: "Lab", hours: 2 });
  expect(history.data.signal).toHaveLength(1);
  expect(history.data.signal[0].value).toBe(-51);

  // What each fault code means, and where to look.
  const faults = (await rpc("faults")).data.faults;
  expect(faults.F01).toEqual({
    title: "The STM32 does not answer",
    hint: expect.stringContaining("NRST"),
    severity: "critical",
  });

  // Serial ports: none on this computer; a link is remembered in the home and shows in the state.
  expect(await rpc("ports")).toEqual({ ok: true, data: { ports: [] } });
  expect(await rpc("link", { box: "Lab", port: "COM8" })).toEqual({ ok: true, data: { port: "COM8" } });
  expect((await box()).port).toBe("COM8");
  expect(await rpc("serial_reset", { box: "Lab" })).toMatchObject({ ok: false, error: expect.stringContaining("COM8") });
  expect(await rpc("link", { box: "Lab" })).toEqual({ ok: true, data: {} });
  expect((await box()).port).toBeUndefined();
});
