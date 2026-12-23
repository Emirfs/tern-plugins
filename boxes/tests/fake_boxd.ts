/**
 * A fake `boxd` for the pane's scenarios and screenshots: the helper's HTTP API (`/health`, `/state`, `/rpc`,
 * `/stop`) over three made-up boxes, no MQTT, no credential store, no real board. The boxes' homes are real
 * folders under the temporary directory, filled when the daemon starts, and the helper's own code reads them
 * (`DeviceHomes`, `ProtocolCards`, `HomeReader`), so the pane shows what it would show over a real home.
 *
 *   bun tests/fake_boxd.ts ensure          start it (or find it) and print its health, as `cli.ts ensure` does
 *   bun tests/fake_boxd.ts stop            stop it and forget the scene
 *   bun tests/fake_boxd.ts scene <name>    fleet (three boxes, the default), nobots (the same without a Bots
 *                                          plugin), withbots (the same beside the real Bots plugin: no
 *                                          made-up folder is named), empty (no boxes), down (`ensure` fails)
 *   bun tests/fake_boxd.ts serve           the daemon itself (what `ensure` starts)
 *
 * It also makes up the data folder of the Bots plugin, `bots` beside its homes, as that plugin would have
 * written it: Bench's bot with a conversation and a record of what it did, Greenhouse's bot with a question
 * that waits, no bot for Roof. Its state names the folder (`fixtureBots`), and the pane reads and writes
 * there instead of the real one: nothing takes what the pane writes, and no agent is behind it.
 *
 * The pane runs it instead of the helper when `BOXES_HELPER=tests/fake_boxd.ts` (see `tests/smoke.json`). The
 * port is `BOXES_PORT`, else `--port N`, else 17431: never the real daemon's 7431.
 */
import { spawn } from "node:child_process";
import { mkdirSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { deflateSync } from "node:zlib";
import { ProtocolCards } from "../helper/cards.ts";
import { FAULTS, isAllowedCommand, isReadOnlyCommand } from "../helper/devices/index.ts";
import { DeviceHomes, dayOf } from "../helper/homes.ts";
import { HomeReader } from "../helper/reading.ts";
import type { Device, State } from "../helper/service.ts";
import { eventText, replyText, requestText, Traffic } from "../helper/traffic.ts";
import type { DeviceEvent, DeviceJob } from "../helper/types.ts";

const FAKE_PORT = 17431;
const SCENES = ["fleet", "nobots", "withbots", "empty", "down"] as const;
type Scene = (typeof SCENES)[number];

const args = process.argv.slice(2);
const flag = (name: string) => {
  const at = args.indexOf(`--${name}`);
  return at >= 0 ? args[at + 1] : undefined;
};
const port = Number(flag("port") ?? process.env.BOXES_PORT) || FAKE_PORT;
/** Everything the fake keeps: the homes it makes and the scene a later `ensure` starts in. */
const root = join(tmpdir(), `boxes-fake-${port}`);
const sceneFile = join(root, "scene");
const url = (path: string) => `http://127.0.0.1:${port}${path}`;

function sceneNow(): Scene {
  try {
    const text = readFileSync(sceneFile, "utf8").trim();
    return SCENES.find((scene) => scene === text) ?? "fleet";
  } catch {
    return "fleet";
  }
}

async function health(): Promise<Record<string, unknown> | undefined> {
  try {
    const response = await fetch(url("/health"), { signal: AbortSignal.timeout(1_500) });
    const body = (await response.json()) as Record<string, unknown>;
    return body.name === "boxd" ? body : undefined;
  } catch {
    return undefined;
  }
}

const post = (path: string, body: unknown = {}) =>
  fetch(url(path), { method: "POST", body: JSON.stringify(body), signal: AbortSignal.timeout(3_000) }).catch(
    () => undefined,
  );

// The made-up boxes.

const BENCH = "fa-0000aaaa";
const GREENHOUSE = "fa-0000bbbb";
const ROOF = "fa-0000cccc";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;

/** A small PNG: a made-up "photo" of a wall unit, so the Files view has pictures to show. */
function picture(width: number, height: number, hue: number): Buffer {
  const raw = Buffer.alloc((width * 3 + 1) * height);
  for (let y = 0; y < height; y++) {
    const row = y * (width * 3 + 1);
    for (let x = 0; x < width; x++) {
      const unit = x > width * 0.2 && x < width * 0.8 && y > height * 0.25 && y < height * 0.5;
      const vent = unit && y > height * 0.42;
      const shade = 0.55 + 0.35 * (y / height);
      const base = unit ? (vent ? 70 : 225) : 110 * shade;
      const at = row + 1 + x * 3;
      raw[at] = Math.min(255, base + (unit ? 0 : hue));
      raw[at + 1] = Math.min(255, base + (unit ? 0 : 20));
      raw[at + 2] = Math.min(255, base + (unit ? 5 : 60 - hue));
    }
  }
  const chunk = (type: string, data: Buffer) => {
    const body = Buffer.concat([Buffer.from(type, "latin1"), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length, 0);
    body.copy(out, 4);
    out.writeUInt32BE(Bun.hash.crc32(body), body.length + 4);
    return out;
  };
  const head = Buffer.alloc(13);
  head.writeUInt32BE(width, 0);
  head.writeUInt32BE(height, 4);
  head.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk("IHDR", head),
    chunk("IDAT", deflateSync(raw)),
    chunk("IEND", Buffer.alloc(0)),
  ]);
}

const NOTES = `# Bench

The box on the desk: a wired bus adapter on the test unit (an indoor unit with its remote on the wall).

## Wiring

- The bus pair goes to the unit's terminals 3 and 4; polarity matters, the adapter's LED stays dark when swapped.
- The ESP32's IO4/IO5 are the STM32's UART; IO12 holds the STM32 in reset while it is low.

## What the unit does

- It polls the remote every 4 s; a missing answer for 3 polls shows \`CH 05\` on the remote.
- Setpoints go in half degrees: byte 6 is \`(°C - 16) * 2\`.

## Open questions

- Byte 9 changes with the fan speed but not one to one: a swing flag in the top bit?
`;

const MEMORY = `# Where I am

Working out the wired bus of the test unit. The card "Wired remote bus" has the frame layout and four commands;
power and mode are verified, fan speed and swing are still guesses.

## Next

1. Send fan speed 1-3 and watch byte 9 on the bus and the unit's flap.
2. Ask the owner whether the remote shows the swing icon while byte 9's top bit is set.

## Do not

- Do not send while the remote is mid-frame: the unit answers \`CH 05\` and needs a power cycle.
`;

const journalOf = (ago: (minutes: number) => string) => `
## ${ago(190)} · message

Work out the bus protocol and keep a protocol card.

- ${ago(189)} \`device_status\` {"device":"Bench"}
- ${ago(188)} \`device_command\` {"device":"Bench","cmd":"STM BUS STATUS"}
- ${ago(186)} \`device_command\` {"device":"Bench","cmd":"STM BUS READ 0"}
> The bus is alive: 9600 baud, a 13-byte frame every 4 s from the remote and the unit's answer 40 ms later.

- ${ago(181)} \`protocol_card\` {"op":"save","title":"Wired remote bus"}
- ${ago(176)} \`device_command\` {"device":"Bench","cmd":"STM BUS SEND A8 41 00 01 00 00 10 00 00 00 00 00 F2"}
- ${ago(175)} \`device_camera\` {"device":"Bench"}
> I opened the card "Wired remote bus" and proved two commands: power on (the unit beeped and the photo shows its flap
> open) and cool mode. Fan speed and swing are in the card as guesses; byte 9 needs another look.

## ${ago(64)} · message

Why did it drop off Wi-Fi this morning?

- ${ago(63)} \`device_watch\` {"device":"Bench","op":"status"}
- ${ago(62)} \`device_command\` {"device":"Bench","cmd":"STATUS"}
  - failed: fa-0000aaaa did not answer within 8 s (offline?).
- ${ago(60)} \`device_command\` {"device":"Bench","cmd":"STATUS"}
> It was offline from 08:12 to 08:19: the access point restarted (every box on it dropped at the same second).
> The board itself is fine: no reset, the uptime kept counting.
`;

interface Fake extends Omit<Device, "events"> {
  /** What the board answers `STATUS` with. */
  status: Record<string, unknown>;
}

class FakeService {
  readonly startedAt = new Date().toISOString();
  rev = Math.floor(Date.now() / 1000);
  scene: Scene = "fleet";
  devices: Fake[] = [];
  readonly homesDir = join(root, "homes");
  readonly botsDir = join(root, "bots");
  homes = new DeviceHomes({ root: this.homesDir });
  cards = new ProtocolCards({ homes: this.homes });
  reader = new HomeReader({ homes: () => this.homes });
  traffic = new Traffic();
  readonly #waiters = new Set<() => void>();
  #beat: ReturnType<typeof setInterval> | undefined;

  constructor(scene: Scene) {
    this.reset(scene);
    this.#beat = setInterval(() => this.#heartbeat(), 15_000);
  }

  stop(): void {
    clearInterval(this.#beat);
    for (const wake of this.#waiters) wake();
  }

  bump(): void {
    this.rev += 1;
    for (const wake of this.#waiters) wake();
  }

  /** The boxes and their homes as the scene has them, from scratch. */
  reset(scene: Scene): void {
    this.scene = scene;
    rmSync(this.homesDir, { recursive: true, force: true });
    this.homes = new DeviceHomes({ root: this.homesDir });
    this.cards = new ProtocolCards({ homes: this.homes });
    this.reader = new HomeReader({ homes: () => this.homes });
    this.traffic = new Traffic();
    this.devices = scene === "fleet" || scene === "nobots" || scene === "withbots" ? this.#fleet() : [];
    rmSync(this.botsDir, { recursive: true, force: true });
    if (scene === "fleet") this.#bots(Date.now());
    this.bump();
  }

  #fleet(): Fake[] {
    const now = Date.now();
    const iso = (agoMs: number) => new Date(now - agoMs).toISOString();
    const running: DeviceJob = {
      kind: "esp",
      target: "esp32-lg",
      version: "0.9.0",
      state: "running",
      stage: "upload",
      done: 412_000,
      total: 981_000,
      startedAt: iso(40_000),
    };
    const devices: Fake[] = [
      {
        id: BENCH,
        label: "Bench",
        aliases: ["desk"],
        board: "lg",
        createdAt: iso(90 * 24 * HOUR),
        online: true,
        lastSeen: iso(9_000),
        info: {
          firmware: "0.8.2",
          ssid: "workshop",
          rssi: -58,
          ip: "192.0.2.17",
          uptimeMs: 5 * HOUR + 12 * MINUTE,
          bootCount: 14,
          romReset: 1,
          idfReset: 3,
          usbHost: true,
          stm: { alive: true, version: "2.1.0", board: "lg", good_version: "2.0.9", watch: true },
          status: {
            at: iso(25 * MINUTE),
            esp: { version: "0.8.2", ssid: "workshop", rssi: -58, uptime_ms: 17_220_000, heap: 148_212, cloud: "up", ota: { slot: "ota_0", pending_verify: false } },
            stm: { device: "lg-bus-stm32", version: "2.1.0", bus: "idle", frames_rx: 4_812, frames_tx: 96, safe: true },
          },
        },
        faults: [],
        job: running,
        port: "COM7",
        status: { version: "0.8.2", ssid: "workshop", rssi: -58, uptime_ms: 18_720_000, heap: 147_904, cloud: "up" },
      },
      {
        id: GREENHOUSE,
        label: "Greenhouse",
        aliases: [],
        board: "rf",
        createdAt: iso(40 * 24 * HOUR),
        online: true,
        lastSeen: iso(21_000),
        info: {
          firmware: "0.8.2",
          ssid: "garden",
          rssi: -83,
          ip: "192.0.2.44",
          uptimeMs: 26 * HOUR,
          bootCount: 51,
          romReset: 1,
          idfReset: 9,
          usbHost: false,
          stm: { alive: false, board: "rf", good_version: "1.4.0", watch: true, reset_cause: "power" },
        },
        faults: [
          { code: "F01", name: "stm_silent", title: FAULTS.F01?.title ?? "", since: iso(34 * MINUTE), count: 3, detail: "no answer to 3 pings; NRST pulsed once" },
          { code: "F11", name: "wifi_weak", title: FAULTS.F11?.title ?? "", since: iso(3 * HOUR), count: 1, detail: "RSSI below -80 dBm since 3 h" },
        ],
        status: { version: "0.8.2", ssid: "garden", rssi: -83, uptime_ms: 93_600_000, heap: 151_020, cloud: "up" },
      },
      {
        id: ROOF,
        label: "Roof",
        aliases: ["outdoor unit"],
        board: "mhi",
        createdAt: iso(200 * 24 * HOUR),
        online: false,
        lastSeen: iso(2 * HOUR + 4 * MINUTE),
        info: {
          firmware: "0.7.4",
          ssid: "workshop",
          rssi: -71,
          ip: "192.0.2.52",
          uptimeMs: 9 * 24 * HOUR,
          bootCount: 7,
          romReset: 1,
          idfReset: 1,
          stm: { alive: true, version: "0.2.9", board: "mhi", good_version: "0.2.9", watch: true },
        },
        faults: [],
        status: {},
      },
    ];
    for (const device of devices) {
      this.homes.ensure(device);
      device.home = this.homes.pathOf(device.id) as string;
    }
    this.#history(BENCH, now, (minutes) => -58 + Math.round(5 * Math.sin(minutes / 37) + (minutes > 150 && minutes < 190 ? -14 : 0)));
    this.#history(GREENHOUSE, now, (minutes) => -80 + Math.round(4 * Math.sin(minutes / 23) - (minutes < 180 ? 3 : 0)));
    this.#history(ROOF, now - 2 * HOUR - 4 * MINUTE, (minutes) => -71 + Math.round(3 * Math.sin(minutes / 31)));
    this.#story(now);
    this.#home(now);
    return devices;
  }

  /** Six hours of heartbeats, one every five minutes, oldest first. */
  #history(deviceId: string, end: number, rssi: (minutesAgo: number) => number): void {
    for (let minutes = 360; minutes >= 5; minutes -= 5)
      this.homes.event(deviceId, {
        name: "heartbeat",
        at: new Date(end - minutes * MINUTE).toISOString(),
        data: { rssi: rssi(minutes), uptime_ms: (400 - minutes) * MINUTE },
      });
  }

  /** What happened on the boxes lately, as events of their homes. */
  #story(now: number): void {
    const tell = (deviceId: string, name: string, agoMs: number, data: Record<string, unknown>) =>
      this.homes.event(deviceId, { name, at: new Date(now - agoMs).toISOString(), data });
    // Bench: a morning of dropping in and out, then an update.
    for (let i = 12; i >= 1; i--) {
      tell(BENCH, "offline", (190 + i * 6) * MINUTE, { silentMs: 150_000 });
      tell(BENCH, "online", (188 + i * 6) * MINUTE, { fw: "0.8.2", ssid: "workshop", rssi: -70 - (i % 4), returned: true });
    }
    tell(BENCH, "usb_host", 75 * MINUTE, { connected: true });
    tell(BENCH, "firmware", 50 * MINUTE, { kind: "stm", version: "2.1.0", ok: true });
    tell(BENCH, "stm_restarted", 49 * MINUTE, { cause: "update" });
    tell(GREENHOUSE, "online", 26 * HOUR, { fw: "0.8.2", ssid: "garden", rssi: -79 });
    tell(GREENHOUSE, "fault", 3 * HOUR, { fault: { code: "F11", name: "wifi_weak", active: true } });
    tell(GREENHOUSE, "fault", 34 * MINUTE, { fault: { code: "F01", name: "stm_silent", active: true, detail: "no answer to 3 pings" } });
    tell(ROOF, "online", 9 * 24 * HOUR, { fw: "0.7.4", ssid: "workshop", rssi: -70 });
    tell(ROOF, "offline", 2 * HOUR + 90_000, { silentMs: 150_000 });
  }

  /** Bench's home as agents left it: a notebook, a memory, a journal, two protocol cards and photos. */
  #home(now: number): void {
    const home = this.homes.need(BENCH);
    this.homes.writeNotes(BENCH, NOTES);
    writeFileSync(join(home, "MEMORY.md"), MEMORY);
    const pad = (n: number) => String(n).padStart(2, "0");
    const clock = (base: number) => (minutes: number) => {
      const at = new Date(base - minutes * MINUTE);
      return `${pad(at.getHours())}:${pad(at.getMinutes())}:${pad(at.getSeconds())}`;
    };
    mkdirSync(join(home, "journal"), { recursive: true });
    writeFileSync(join(home, "journal", `${dayOf(new Date(now))}.md`), journalOf(clock(now)));
    for (const days of [1, 3]) {
      const then = now - days * 24 * HOUR;
      writeFileSync(
        join(home, "journal", `${dayOf(new Date(then))}.md`),
        `\n## ${clock(then)(30)} · check\n\nThe daily look at the bus.\n\n- ${clock(then)(29)} \`device_status\` {"device":"Bench"}\n> Nothing new: the unit answers every poll.\n`,
      );
    }
    const bench = { id: BENCH, label: "Bench" };
    // The cards were written days and hours ago, not as the fake started.
    let written = now - 3 * 24 * HOUR;
    this.cards = new ProtocolCards({ homes: this.homes, now: () => written });
    this.cards.save(bench, {
      title: "Infrared remote",
      medium: "ir",
      brand: "Northwind",
      model: "RC-12",
      frequency: "38 kHz",
      encoding: "pulse distance, LSB first",
      examples: ["C4 D3 64 80 00 24 C0 E0"],
      confidence: "guess",
      notes: "Captured once with the photodiode on IO14; nothing sent yet.",
    });
    written = now - 175 * MINUTE;
    this.cards.save(bench, {
      title: "Wired remote bus",
      medium: "bus",
      brand: "Northwind",
      model: "NW-35 indoor unit",
      encoding: "9600 baud, 8E1, half duplex",
      layout: "13 bytes: A8, source, destination, command, 8 data bytes, checksum",
      checksum: "XOR of bytes 0-11",
      examples: ["A8 41 00 01 00 00 10 00 00 00 00 00 F2", "A8 00 41 81 01 02 10 18 00 03 00 00 7D"],
      commands: [
        { name: "Power on", meaning: "Turns the unit on; it beeps once", direction: "to_unit", frame: "A8 41 00 01 01 …", status: "verified", evidence: [{ kind: "camera", detail: "camera/unit-on.png: the flap is open" }] },
        { name: "Mode cool", meaning: "Cooling, compressor on demand", direction: "to_unit", frame: "A8 41 00 02 03 …", status: "verified", evidence: [{ kind: "bus", detail: "the unit answered 81 with mode 03" }] },
        { name: "Fan speed", meaning: "1 low, 2 medium, 3 high", direction: "to_unit", params: "byte 9, low nibble", status: "guess" },
        { name: "Swing", meaning: "Flap swings while set", direction: "to_unit", params: "byte 9, top bit", status: "guess" },
      ],
      fields: [
        { byte: "6", name: "Setpoint", values: "(°C - 16) × 2", unit: "°C", status: "verified", evidence: [{ kind: "owner", detail: "the remote showed 24 °C for 0x10" }] },
        { byte: "7", name: "Room temperature", values: "°C × 2", unit: "°C", status: "guess" },
      ],
      confidence: "partial",
      notes: "The unit polls every 4 s. Never send while the remote is mid-frame.",
    });
    const shots = [
      ["unit-on.png", 30, 176],
      ["unit-flap.png", 60, 120],
      ["remote-display.png", 0, 61],
    ] as const;
    for (const [name, hue, minutes] of shots) {
      const file = join(home, "camera", name);
      writeFileSync(file, picture(480, 300, hue));
      const at = new Date(now - minutes * MINUTE);
      utimesSync(file, at, at);
    }
    writeFileSync(join(home, "reports", "bus-first-look.md"), "# The bus, first look\n\n9600 baud, 13-byte frames, a poll every 4 s.\n");
    writeFileSync(join(home, "serial", `${dayOf(new Date(now))}.log`), "08:19:02.114 < I (812) wifi: connected to workshop\n");
  }

  #heartbeat(): void {
    for (const device of this.devices) {
      if (!device.online) continue;
      const rssi = Number(device.info?.rssi ?? -60) + (Math.random() < 0.5 ? 0 : 1) - (Math.random() < 0.5 ? 0 : 1);
      device.lastSeen = new Date().toISOString();
      this.event(device.id, { name: "heartbeat", at: device.lastSeen, data: { rssi, uptime_ms: Number(device.info?.uptimeMs ?? 0) } });
    }
    this.bump();
  }

  event(deviceId: string, event: DeviceEvent): void {
    this.#wire(deviceId);
    this.traffic.add(deviceId, { at: event.at, kind: "event", text: eventText(event) });
    this.homes.event(deviceId, event);
  }

  #wire(deviceId: string): void {
    if (this.traffic.has(deviceId)) return;
    const older = this.homes
      .events(deviceId, { limit: 30, heartbeats: true, days: 2 })
      .reverse()
      .map((event) => ({ at: event.at, kind: "event" as const, text: eventText(event) }));
    this.traffic.seed(deviceId, older);
  }

  /** The Bots plugin's data folder as that plugin would have left it, for the boxes of the fleet. */
  #bots(now: number): void {
    const at = (minutesAgo: number) => Math.floor((now - minutesAgo * MINUTE) / 1000);
    const lines = (entries: object[]) => `${entries.map((entry) => JSON.stringify(entry)).join("\n")}\n`;
    const bench = this.homes.need(BENCH);
    const greenhouse = this.homes.need(GREENHOUSE);
    const question = {
      id: "q-7c1e",
      text: "The STM32 has not answered since this morning. I can pulse its reset line once more, or leave it for you to look at the wiring first. Which one?",
      choices: ["Pulse its reset line", "Leave it, I will look", "Ask me again tomorrow"],
    };
    for (const dir of ["wake", "requests", "answers", "bots/bench", "bots/greenhouse", "bots/planner"]) {
      mkdirSync(join(this.botsDir, dir), { recursive: true });
    }
    writeFileSync(
      join(this.botsDir, "bots.json"),
      JSON.stringify({
        v: 1,
        bots: [
          {
            handle: "planner",
            name: "Planner",
            role: "Keeps the week's plan",
            enabled: true,
            paused: false,
            state: "idle",
            folder: join(root, "elsewhere"),
          },
          {
            handle: "bench",
            name: "Bench",
            role: "Looks after the box Bench",
            enabled: true,
            paused: false,
            state: "idle",
            job: "You look after the ESP box Bench.",
            last_wake: { at: new Date(now - 100 * MINUTE).toISOString(), trigger: "owner" },
            waiting: 0,
            // The same folder as the box's home, written the other way round.
            folder: `${bench.replaceAll("\\", "/")}/`,
          },
          {
            handle: "greenhouse",
            name: "Greenhouse",
            role: "Looks after the box Greenhouse",
            enabled: true,
            paused: false,
            state: "idle",
            folder: greenhouse,
            ask: { ...question, at: new Date(now - 12 * MINUTE).toISOString() },
          },
        ],
      }),
    );
    writeFileSync(
      join(this.botsDir, "bots", "bench", "chat.jsonl"),
      lines([
        { at: at(26 * 60), kind: "routine", op: "added", by: "owner", text: "Every morning at 08:00, check the box and say what changed" },
        { at: at(210), kind: "owner", text: "Work out the bus protocol and keep a protocol card." },
        {
          at: at(190),
          kind: "bot",
          via: "tell",
          text: "The bus is alive: 9600 baud, a 13-byte frame every 4 s from the remote and the unit's answer 40 ms later.\n\nI opened the card **Wired remote bus** and proved two commands:\n\n- **Power on**: the unit beeped and the photo shows its flap open.\n- **Mode cool**: the unit answered `81` with mode `03`.\n\nFan speed and swing are in the card as guesses; byte 9 needs another look.",
        },
        { at: at(185), kind: "ask", id: "q-51aa", text: "May I send the swing command to see what byte 9 does? The flap will move.", choices: ["Yes, send it", "Not now"] },
        { at: at(180), kind: "answer", ask: "q-51aa", text: "Not now" },
        { at: at(120), kind: "wake", trigger: "schedule", text: "Check the box and say what changed" },
        { at: at(118), kind: "bot", via: "turn", text: "Nothing changed since yesterday: online, strong signal, no faults." },
        { at: at(100), kind: "owner", text: "Why did it drop off Wi-Fi this morning?" },
        {
          at: at(95),
          kind: "bot",
          via: "tell",
          text: "It was offline from 08:12 to 08:19: the access point restarted (every box on it dropped at the same second). The board itself is fine: no reset, the uptime kept counting.",
        },
      ]),
    );
    writeFileSync(
      join(this.botsDir, "bots", "bench", "activity.jsonl"),
      lines([
        { at: at(26 * 60 + 5), kind: "setup", text: "Made by Boxes.", detail: "Looks after the box Bench" },
        { at: at(26 * 60), kind: "routine", text: "You added a routine.", detail: "Every morning at 08:00, check the box and say what changed" },
        { at: at(210), kind: "wake", text: "You wrote to it.", detail: "Work out the bus protocol and keep a protocol card." },
        { at: at(190), kind: "told", text: "It told you what it found.", detail: "The bus is alive: 9600 baud, a 13-byte frame every 4 s…" },
        { at: at(186), kind: "recipe", text: "It saved a recipe.", detail: "decode-a-bus-frame" },
        { at: at(185), kind: "ask", text: "It asked you.", detail: "May I send the swing command to see what byte 9 does?" },
        { at: at(184), kind: "turn", text: "Its turn took 24 min." },
        { at: at(180), kind: "answer", text: "You answered.", detail: "Not now" },
        { at: at(120), kind: "wake", text: "A routine started it.", detail: "Check the box and say what changed" },
        { at: at(118), kind: "turn", text: "Its turn took 2 min." },
        { at: at(100), kind: "wake", text: "You wrote to it.", detail: "Why did it drop off Wi-Fi this morning?" },
        { at: at(97), kind: "failure", text: "A tool call failed.", detail: "device_command STATUS: Bench did not answer within 8 s" },
        { at: at(95), kind: "turn", text: "Its turn took 5 min." },
      ]),
    );
    writeFileSync(
      join(this.botsDir, "bots", "greenhouse", "chat.jsonl"),
      lines([
        { at: at(40), kind: "owner", text: "What is this box doing right now?" },
        { at: at(36), kind: "bot", via: "tell", text: "It is online on a very weak signal (-83 dBm), and its STM32 does not answer: fault **F01** since this morning, three times." },
        { at: at(12), kind: "ask", ...question },
      ]),
    );
    writeFileSync(
      join(this.botsDir, "bots", "greenhouse", "activity.jsonl"),
      lines([
        { at: at(40), kind: "wake", text: "You wrote to it.", detail: "What is this box doing right now?" },
        { at: at(12), kind: "ask", text: "It asked you.", detail: question.text },
      ]),
    );
  }

  state(): State & { fixtureBots?: string } {
    return {
      // `withbots` names none: the pane then reads the folder of the Bots plugin that is loaded beside it.
      ...(this.scene === "withbots" ? {} : { fixtureBots: this.botsDir }),
      rev: this.rev,
      brokers:
        this.devices.length === 0
          ? []
          : [
              { host: "broker-a.example.net", port: 8883, state: "connected" },
              { host: "broker-b.example.net", port: 8883, state: "closed", error: "connection refused" },
            ],
      signingKey: true,
      releasesDir: join(root, "releases"),
      homesDir: this.homesDir,
      devices: this.devices.map(({ status: _status, ...device }) => ({
        ...device,
        events: this.homes.events(device.id, { limit: 20, days: 14 }).map((event) => ({
          name: event.name,
          at: event.at,
          text: wordsOf(device.label, event),
        })),
      })),
    };
  }

  async changedSince(rev: number, timeoutMs: number): Promise<State> {
    if (this.rev === rev) {
      const { promise, resolve } = Promise.withResolvers<void>();
      const timer = setTimeout(resolve, timeoutMs);
      this.#waiters.add(resolve);
      await promise;
      clearTimeout(timer);
      this.#waiters.delete(resolve);
    }
    return this.state();
  }

  #box(args: Record<string, unknown>): Fake {
    const name = String(args.box ?? "").toLowerCase();
    const found = this.devices.find(
      (device) => device.id === args.box || device.label.toLowerCase() === name || device.aliases.some((alias) => alias.toLowerCase() === name),
    );
    if (!found) throw new Error(`No device is called "${String(args.box)}".`);
    return found;
  }

  /** What a board answers a request with, on the wire as the daemon shows it. */
  #ask(device: Fake, message: Record<string, unknown>, answer: () => Record<string, unknown>): Record<string, unknown> {
    const at = () => new Date().toISOString();
    this.#wire(device.id);
    this.traffic.add(device.id, { at: at(), kind: "tx", text: requestText(message) });
    if (!device.online) {
      const error = `${device.id} did not answer within 8 s (offline?).`;
      this.traffic.add(device.id, { at: at(), kind: "error", text: error });
      throw new Error(error);
    }
    const reply = answer();
    this.traffic.add(device.id, { at: at(), kind: "rx", text: replyText(reply) });
    return reply;
  }

  #command(device: Fake, cmd: string): Record<string, unknown> {
    const line = cmd.trim();
    if (!isAllowedCommand(line)) throw new Error(`The device does not accept "${line}".`);
    return this.#ask(device, { type: "cmd", cmd: line }, () => {
      if (line === "STATUS") return device.status;
      if (line.startsWith("PING ")) return { pong: line.slice(5) };
      if (line === "STM STATUS")
        return device.info?.stm?.alive === false
          ? { kind: "error", error: "stm_timeout" }
          : { device: `${device.board}-stm32`, version: device.info?.stm?.version, bus: "idle", safe: true };
      if (line === "GPIO LIST") return { pins: [{ pin: 4, mode: "uart", role: "stm_tx" }, { pin: 5, mode: "uart", role: "stm_rx" }, { pin: 12, mode: "out", level: 1, role: "stm_nrst" }] };
      return { ok: true };
    });
  }

  run(op: string, args: Record<string, unknown>): unknown {
    switch (op) {
      case "list":
        return this.state().devices;
      case "faults":
        return { faults: Object.fromEntries(Object.entries(FAULTS).map(([code, fault]) => [code, { title: fault.title, hint: fault.hint, severity: fault.severity }])) };
      case "classify": {
        const cmd = String(args.cmd ?? "").trim();
        const allowed = isAllowedCommand(cmd);
        return { allowed, readOnly: allowed && isReadOnlyCommand(cmd) };
      }
      case "command":
        return this.#command(this.#box(args), String(args.cmd ?? ""));
      case "status": {
        const device = this.#box(args);
        const esp = this.#command(device, "STATUS");
        const stm = device.board === "arm" ? undefined : this.#command(device, "STM STATUS");
        const silent = stm?.kind === "error";
        const status = { at: new Date().toISOString(), esp, ...(stm && !silent ? { stm } : {}), ...(silent ? { stmError: String(stm.error) } : {}) };
        device.info = { ...device.info, status };
        this.bump();
        return status;
      }
      case "request": {
        const device = this.#box(args);
        const message = args.message as Record<string, unknown>;
        return this.#ask(device, message, () => {
          if (message.type === "wifi" && message.op === "list") return { networks: [{ ssid: String(device.info?.ssid), current: true }, { ssid: "workshop-guest" }] };
          if (message.type === "wifi" && message.op === "scan")
            return { networks: [{ ssid: "workshop", rssi: -57, ch: 6 }, { ssid: "workshop-guest", rssi: -61, ch: 6 }, { ssid: "garden", rssi: -84, ch: 11 }] };
          return { ok: true };
        });
      }
      case "camera":
        throw new Error(`${this.#box(args).label} has no camera.`);
      case "events": {
        const device = this.#box(args);
        const limit = typeof args.limit === "number" ? args.limit : 50;
        return {
          events: this.homes.events(device.id, { limit }).map((event) => ({ name: event.name, at: event.at, text: wordsOf(device.label, event), data: event.data })),
        };
      }
      case "releases": {
        const device = this.#box(args);
        const releases = join(root, "releases");
        return {
          releases:
            device.board === "arm"
              ? []
              : [
                  { kind: "esp", target: `esp32-${device.board}`, version: "0.9.0", size: 981_000, path: join(releases, `esp32-${device.board}-0.9.0.bin`) },
                  { kind: "esp", target: `esp32-${device.board}`, version: "0.8.2", size: 978_400, path: join(releases, `esp32-${device.board}-0.8.2.bin`) },
                  { kind: "stm", target: `${device.board}-stm32`, version: "2.1.0", size: 61_440, path: join(releases, `${device.board}-stm32-2.1.0.bin`) },
                ],
        };
      }
      case "firmware": {
        const device = this.#box(args);
        device.job = { kind: "esp", target: `esp32-${device.board}`, version: String(args.version ?? "0.9.0"), state: "running", stage: "begin", startedAt: new Date().toISOString() };
        this.bump();
        return { started: true };
      }
      case "firmware_cancel": {
        const device = this.#box(args);
        const cancelled = device.job?.state === "running";
        if (device.job && cancelled) device.job = { ...device.job, state: "failed", stage: device.job.stage, error: "cancelled", finishedAt: new Date().toISOString() };
        this.bump();
        return { cancelled };
      }
      case "rename": {
        const device = this.#box(args);
        if (typeof args.label === "string") device.label = args.label;
        if (Array.isArray(args.aliases)) device.aliases = args.aliases.map(String);
        if (args.board !== undefined) {
          if (args.board === null) delete device.board;
          else device.board = args.board as NonNullable<Fake["board"]>;
        }
        this.bump();
        return device;
      }
      case "remove": {
        const device = this.#box(args);
        this.devices = this.devices.filter((each) => each !== device);
        this.bump();
        return { id: device.id };
      }
      case "generate":
      case "add": {
        const label = String(args.label ?? "Box");
        const id = typeof args.id === "string" && args.id ? args.id : "fa-0000dddd";
        const device: Fake = { id, label, aliases: [], createdAt: new Date().toISOString(), online: false, faults: [], status: {} };
        this.homes.ensure(device);
        device.home = this.homes.pathOf(id) as string;
        this.devices = [...this.devices, device].sort((a, b) => a.label.localeCompare(b.label));
        this.bump();
        return op === "generate" ? { id, key: "ab".repeat(32) } : { id };
      }
      case "import":
        throw new Error(`There is no file at ${String(args.path)}.`);
      case "ports":
        return {
          ports: [
            { port: "COM7", description: "USB JTAG/serial debug unit", vid: "303A", pid: "1001", esp: true, deviceId: BENCH, open: true },
            { port: "COM3", description: "Communications Port", esp: false, open: false },
          ],
        };
      case "link": {
        const device = this.#box(args);
        if (typeof args.port === "string" && args.port) device.port = args.port;
        else delete device.port;
        this.bump();
        return device.port ? { port: device.port } : {};
      }
      case "serial_reset":
        return { reset: true };
      case "home": {
        const device = this.#box(args);
        const all = this.cards.list(device.id).map((card) => ({
          id: card.id,
          title: card.title,
          ...(card.medium ? { medium: card.medium } : {}),
          ...(card.brand ? { brand: card.brand } : {}),
          ...(card.model ? { model: card.model } : {}),
          confidence: card.confidence,
          commands: card.commands?.length ?? 0,
          verified: card.commands?.filter((command) => command.status === "verified").length ?? 0,
          fields: card.fields?.length ?? 0,
          examples: card.examples.length,
          updatedAt: card.updatedAt,
        }));
        return { ...this.reader.overview(device.id), cards: all };
      }
      case "card": {
        const device = this.#box(args);
        const { card, ...report } = this.cards.report(device, String(args.id));
        return { id: card.id, title: card.title, confidence: card.confidence, updatedAt: card.updatedAt, ...report };
      }
      case "journal":
        return this.reader.journal(this.#box(args).id, typeof args.day === "string" ? args.day : undefined);
      case "document":
        return this.reader.document(this.#box(args).id, String(args.name));
      case "history":
        return this.reader.history(this.#box(args).id, typeof args.hours === "number" ? args.hours : undefined);
      case "traffic": {
        const device = this.#box(args);
        this.#wire(device.id);
        const serial =
          device.port === undefined
            ? []
            : [
                { at: new Date(Date.now() - 170_000).toISOString(), kind: "serial-rx" as const, text: "I (18713377) bus: poll from remote, answered in 38 ms" },
                { at: new Date(Date.now() - 50_000).toISOString(), kind: "serial-rx" as const, text: "I (18833391) ota: chunk 412/981 written to ota_1" },
              ];
        return { lines: this.traffic.list(device.id, typeof args.limit === "number" ? args.limit : 200, serial), ...(device.port ? { port: device.port } : {}) };
      }
      case "settings":
        return { homesDir: this.homesDir, signingKey: true };
      case "news":
        return { lines: [] };
      default:
        throw new Error(`boxd has no operation "${op}".`);
    }
  }
}

/** An event as the daemon words it for a person. */
function wordsOf(label: string, event: DeviceEvent): string {
  const { data } = event;
  switch (event.name) {
    case "online":
      return `${label} is online: Wi-Fi ${String(data.ssid)} (RSSI ${String(data.rssi)} dBm), firmware ${String(data.fw)}.`;
    case "offline":
      return `${label} is offline: nothing from it for ${Math.round(Number(data.silentMs) / 1000)} s (power or internet may be down).`;
    case "fault": {
      const fault = (data.fault ?? {}) as { code?: string; detail?: string };
      return `${label}: fault ${String(fault.code)} ${FAULTS[String(fault.code)]?.title ?? ""}${fault.detail ? ` (${fault.detail})` : ""}.`;
    }
    case "firmware":
      return `${label}: ${String(data.kind)} firmware ${String(data.version)} ${data.ok ? "installed" : "failed"}.`;
    case "usb_host":
      return `${label}: a computer was ${data.connected ? "connected to" : "taken off"} its USB port.`;
    case "stm_restarted":
      return `${label}: its STM32 restarted (${String(data.cause)}).`;
    default:
      return event.name;
  }
}

async function serve(): Promise<void> {
  mkdirSync(root, { recursive: true });
  const first = sceneNow();
  const service = new FakeService(first === "down" ? "fleet" : first);
  const json = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json; charset=utf-8" } });
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port,
    idleTimeout: 0,
    async fetch(request) {
      const where = new URL(request.url);
      const route = `${request.method} ${where.pathname}`;
      if (route === "GET /health")
        return json({ ok: true, name: "boxd", version: "0.0.0-fake", build: "fake", pid: process.pid, startedAt: service.startedAt, data: root, port, problems: [], scene: service.scene });
      if (route === "GET /state") {
        const wait = where.searchParams.get("wait");
        if (wait === null) return json(service.state());
        return json(await service.changedSince(Number(wait), Math.min(Number(where.searchParams.get("timeout") ?? 25_000), 25_000)));
      }
      if (route === "POST /rpc") {
        const { op, ...rest } = ((await request.json().catch(() => ({}))) ?? {}) as Record<string, unknown>;
        try {
          return json({ ok: true, data: service.run(String(op), rest) });
        } catch (error) {
          return json({ ok: false, error: error instanceof Error ? error.message : String(error) });
        }
      }
      if (route === "POST /scene") {
        const { scene } = (await request.json().catch(() => ({}))) as { scene?: Scene };
        service.reset(SCENES.find((each) => each === scene && each !== "down") ?? "fleet");
        return json({ ok: true });
      }
      if (route === "POST /stop") {
        setTimeout(() => {
          service.stop();
          void server.stop(true).finally(() => process.exit(0));
        }, 20);
        return json({ ok: true });
      }
      return json({ ok: false, error: `boxd has no ${route}.` }, 404);
    },
  });
}

async function ensure(): Promise<number> {
  const scene = sceneNow();
  if (scene === "down") {
    await post("/stop");
    console.error(`boxd did not start on port ${port}; see ${join(root, "boxd.log")}.`);
    return 1;
  }
  let running = await health();
  if (running && running.scene !== scene) {
    await post("/scene", { scene });
    running = await health();
  }
  if (!running) {
    mkdirSync(root, { recursive: true });
    spawn(process.execPath, [import.meta.path, "serve", "--port", String(port)], {
      cwd: root,
      detached: true,
      stdio: "ignore",
      windowsHide: true,
    }).unref();
    const deadline = Date.now() + 20_000;
    while (!running && Date.now() < deadline) {
      await Bun.sleep(150);
      running = await health();
    }
  }
  if (!running) {
    console.error(`The fake boxd did not start on port ${port}.`);
    return 1;
  }
  console.log(JSON.stringify(running));
  return 0;
}

switch (args[0]) {
  case "serve":
    await serve();
    break;
  case "ensure":
    process.exitCode = await ensure();
    break;
  case "stop":
    await post("/stop");
    // The next run starts from the default scene again.
    rmSync(sceneFile, { force: true });
    break;
  case "scene": {
    const scene = SCENES.find((each) => each === args[1]);
    if (!scene) {
      console.error(`A scene is one of ${SCENES.join(", ")}.`);
      process.exitCode = 1;
      break;
    }
    mkdirSync(root, { recursive: true });
    writeFileSync(sceneFile, scene);
    if (scene === "down") await post("/stop");
    else await post("/scene", { scene });
    console.log(`scene ${scene}`);
    break;
  }
  default:
    console.error("Usage: bun tests/fake_boxd.ts ensure | stop | scene <fleet|nobots|empty|down> | serve   [--port N]");
    process.exitCode = 1;
}
