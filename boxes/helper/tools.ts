/**
 * The tools that read and control the user's ESP devices, served to agents over MCP (`mcp.ts`). The daemon
 * hands them a `DeviceAccess`; a tool never sees keys, brokers or the firmware signing key. Whether a call
 * needs the user's approval is the calling engine's business: a call that arrives runs, unless the tool
 * refuses it (a command line the firmware would not take, a card that breaks its rules).
 */
import { stat } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import {
  ARM_OPS,
  CAMERA_RESOLUTIONS,
  type DeviceMessage,
  DISPLAY_COLUMNS,
  DISPLAY_ROWS,
  displayLine,
  FAULTS,
  isAllowedCommand,
  LABEL_KEYS,
  LABEL_NONE,
  LABEL_OPS,
  nameKey,
  STM_WATCH_OPS,
  WIFI_OPS,
} from "./devices/index.ts";
import { errorText, ToolError } from "./errors.ts";
import { absolutePath } from "./paths.ts";
import {
  checked,
  type DevicePhoto,
  type FirmwareRelease,
  type ProtocolCard,
  type ProtocolCardInput,
  type ProtocolCommand,
  type ProtocolField,
  protocolCommandRule,
  protocolFieldRule,
  type Rule,
  type UsbPort,
} from "./types.ts";

export type ToolArgs = Record<string, unknown>;

export interface ToolContext {
  /** The calling agent's working directory: relative paths start there. */
  root: string;
  /** Aborted when the caller goes away. */
  signal: AbortSignal;
}

export interface ToolOutcome {
  ok: boolean;
  output: string;
}

/** A tool call that passed every check that changes nothing; `run` does the work. */
export interface PreparedCall {
  /** What the call does, in one line: the daemon's log keeps it. Never a key or a password. */
  summary: string;
  run(): Promise<ToolOutcome>;
}

export interface DeviceTool {
  definition: { name: string; description: string; parameters: Record<string, unknown> };
  /** Throws `ToolError` when the call cannot work. */
  prepare(args: ToolArgs, context: ToolContext): Promise<PreparedCall>;
}

function stringArg(args: ToolArgs, key: string): string {
  const value = args[key];
  if (typeof value !== "string") throw new ToolError(`"${key}" must be a string.`);
  return value;
}

function optionalString(args: ToolArgs, key: string): string | undefined {
  const value = args[key];
  return typeof value === "string" && value !== "" ? value : undefined;
}

/** A device as the agent sees it: never its key. */
export interface DeviceListing {
  id: string;
  label: string;
  aliases: readonly string[];
  online: boolean;
  lastSeen?: string;
  firmware?: string;
  /** lg, mhi, toshiba, rf, vmi or arm. */
  board?: string;
}

/** What the daemon offers the tools: the user's devices and a way to ask them something. */
export interface DeviceAccess {
  list(): DeviceListing[];
  /** Resolves with the board's reply data; rejects with a message for the model (offline, no broker). */
  request(deviceId: string, message: DeviceMessage, timeoutMs?: number): Promise<Record<string, unknown>>;
  /** Takes a photo with the arm box's camera and saves it as a JPEG file. */
  camera(deviceId: string, options: { resolution?: string; quality?: number }): Promise<DevicePhoto>;
  releases(deviceId: string): FirmwareRelease[];
  /** Starts an update; it runs on and `job` tells how it goes. */
  firmware(params: {
    deviceId: string;
    kind: FirmwareRelease["kind"];
    path: string;
    version?: string;
  }): Promise<void>;
  job(deviceId: string): object | undefined;
  /**
   * Adds or updates every device of a `devices.json` at this absolute path; keys go straight to the credential
   * store. Resolves with the ids; rejects with a message for the model.
   */
  import(path: string): Promise<string[]>;
  /** Adds a new device with a random key for a board that has none yet; the key is returned this once. */
  generate(params: { deviceId?: string; label: string }): Promise<{ id: string; key: string }>;
}

/** What the homes, the serial ports and the cameras add to `DeviceAccess`. */
export interface DeviceHomeAccess {
  /** The device notebook: its Markdown and revision (0 while empty). */
  notes(deviceId: string): { text: string; revision: number };
  /** Replaces the notebook; returns the new revision. */
  writeNotes(deviceId: string, text: string): number;
  /** The device's protocol cards, newest first. */
  cards(deviceId: string): ProtocolCard[];
  /** Adds a card, or updates the one with `id`; returns it as stored. */
  saveCard(deviceId: string, card: ProtocolCardInput): ProtocolCard;
  /** Writes one command or field into a card at once; returns the card as stored. */
  saveFinding(
    deviceId: string,
    cardId: string,
    finding: { command: ProtocolCommand } | { field: ProtocolField },
  ): ProtocolCard;
  /** Writes an Excel workbook into the device's home folder, `reports/` unless the path says where; returns where it went. */
  writeSheet(deviceId: string, path: string, sheets: DeviceSheet[]): string;
  /** Boards on USB of this computer. */
  usb: DeviceUsbAccess;
  /** The device's cameras on the network: list them, keep a frame in its home. */
  feeds: {
    list(deviceId: string): { name: string; url: string; kind: string }[];
    snapshot(deviceId: string, camera: number): Promise<string>;
  };
}

/** The serial ports of this computer and the boards on them. */
export interface DeviceUsbAccess {
  ports(): Promise<UsbPort[]>;
  link(deviceId: string, port: string | undefined): void;
  read(deviceId: string, lines: number, filter?: string): { at: string; text: string; kind: string }[];
  send(deviceId: string, text: string): void;
  reset(deviceId: string): void;
  identify(): Promise<{ deviceId: string; port: string }[]>;
  flash(deviceId: string, image: string, offset: string): Promise<string>;
  /** How esptool runs here; undefined when it is not installed. */
  esptool(): Promise<string | undefined>;
}

/** One sheet of a workbook `device_sheet` writes: its name and rows (the first row is the bold header). */
export interface DeviceSheet {
  name: string;
  rows: (string | number | boolean | null)[][];
}

/** Where a device project keeps its devices.json, tried in this order inside a folder. */
const DEVICES_FILES = ["devices.json", "private/devices.json", "server/devices.json", "config/devices.json"];

/** The devices.json a path names: the file itself, or the first of `DEVICES_FILES` inside the folder. */
async function devicesFile(path: string): Promise<string> {
  const info = await stat(path).catch(() => undefined);
  if (info === undefined) throw new ToolError(`There is nothing at ${path}.`);
  if (info.isFile()) return path;
  for (const candidate of DEVICES_FILES) {
    const file = join(path, candidate);
    if ((await stat(file).catch(() => undefined))?.isFile()) return file;
  }
  throw new ToolError(
    `No devices.json in ${path} (looked for ${DEVICES_FILES.join(", ")}). Give the file's path, or search for it.`,
  );
}

/** The first rows of the OLED are the board's own header; the agent writes from row 2 by default. */
const FIRST_FREE_ROW = 2;
const DISPLAY_TIMEOUT_MS = 10_000;
/** `STM BUS SEND` waits up to 9 s on the board, so a command may take a while to answer. */
const COMMAND_TIMEOUT_MS = 12_000;

const deviceParameter = {
  type: "string",
  description: "The device's id, label or alias (see device_list). May be left out when there is only one.",
} as const;

/**
 * The device a name means: its id, its label or one of its aliases, case and Turkish letters folded. Without a
 * name, the only device there is. An unknown name, or one that fits two devices, is an error that lists them.
 */
export function findDevice<T extends { id: string; label: string; aliases: readonly string[] }>(
  devices: readonly T[],
  asked: string | undefined,
): T {
  if (devices.length === 0) throw new ToolError("No device is set up.");
  const names = devices.map((device) => device.label).join(", ");
  if (asked === undefined) {
    if (devices.length === 1) return devices[0] as T;
    throw new ToolError(`Say which device: ${names}.`);
  }
  const exact = devices.find((device) => device.id === asked);
  if (exact) return exact;
  const key = nameKey(asked);
  const found = devices.filter((device) =>
    [device.id, device.label, ...device.aliases].some((name) => nameKey(name) === key),
  );
  if (found.length > 1)
    throw new ToolError(
      `"${asked}" names more than one device: ${found.map((device) => `${device.label} (${device.id})`).join(", ")}. Use the id.`,
    );
  if (!found[0]) throw new ToolError(`No device is called "${asked}". Devices: ${names}.`);
  return found[0];
}

async function ask(
  access: DeviceAccess,
  device: DeviceListing,
  message: DeviceMessage,
  timeoutMs: number,
): Promise<Record<string, unknown>> {
  try {
    return await access.request(device.id, message, timeoutMs);
  } catch (error) {
    throw new ToolError(errorText(error));
  }
}

const named = (device: DeviceListing) => `${device.label} (${device.id})`;

export function deviceTools(access: DeviceAccess & DeviceHomeAccess): DeviceTool[] {
  const resolve = (args: ToolArgs) => findDevice(access.list(), optionalString(args, "device"));
  /** A finding the model wrote, checked against its shape; the error says what to fix. */
  const finding = <T>(rule: Rule, value: unknown, name: string) => checked<T>(rule, value, name, ToolError);

  const list: DeviceTool = {
    definition: {
      name: "device_list",
      description:
        "List the user's ESP devices (field boxes reached over the internet): id, label, aliases, whether each is online and when it was last seen.",
      parameters: { type: "object", properties: {}, additionalProperties: false },
    },
    async prepare() {
      return {
        summary: "List devices",
        run: async () => ({ ok: true, output: JSON.stringify(access.list()) }),
      };
    },
  };

  const status: DeviceTool = {
    definition: {
      name: "device_status",
      description:
        "Read a device's status: the ESP32 (firmware, Wi-Fi, signal, cloud link, uptime) and its STM32 (STATUS and STM STATUS). Changes nothing. Fails when the device does not answer (offline).",
      parameters: {
        type: "object",
        properties: { device: deviceParameter },
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      return {
        summary: `Status of ${named(device)}`,
        run: async () => {
          const esp = await ask(access, device, { type: "cmd", cmd: "STATUS" }, COMMAND_TIMEOUT_MS);
          // A board without an STM32 (the arm box) answers this one with an error; that is a status too.
          const stm32 = await ask(
            access,
            device,
            { type: "cmd", cmd: "STM STATUS" },
            COMMAND_TIMEOUT_MS,
          ).catch((error: unknown) => ({ error: errorText(error) }));
          return { ok: true, output: JSON.stringify({ device: device.id, esp, stm32 }) };
        },
      };
    },
  };

  const command: DeviceTool = {
    definition: {
      name: "device_command",
      description:
        "Send one command line to a device. Allowed: STATUS, PING <token>, GPIO [LIST | READ <pin> | MODE <pin> <in|up|down|out|od> | WRITE <pin> <0|1>], STM STATUS, STM PING <token>, STM GPIO [LIST | PORT <A-F> | READ <pin> | MODE … | WRITE …], STM OLED <row> <text>, STM RF <…>, STM BUS <…>, STM BLU <…>. " +
        "Reads (STATUS, PING, GPIO LIST/READ, STM GPIO LIST/PORT/READ, STM RF STATUS, STM BLU INFO) change nothing; anything else changes the board. Returns the board's JSON reply.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          cmd: { type: "string", minLength: 1, description: "The command, one line, e.g. GPIO READ 5." },
        },
        required: ["cmd"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const cmd = stringArg(args, "cmd").trim();
      if (!isAllowedCommand(cmd))
        throw new ToolError(
          `The device does not accept "${cmd}". See this tool's description for the allowed commands.`,
        );
      return {
        summary: `${named(device)}: ${cmd}`,
        run: async () => {
          const reply = await ask(access, device, { type: "cmd", cmd }, COMMAND_TIMEOUT_MS);
          return { ok: reply.error === undefined, output: JSON.stringify(reply) };
        },
      };
    },
  };

  const display: DeviceTool = {
    definition: {
      name: "device_display",
      description:
        `Show text on a device's 128x64 OLED for the technician on site. Rows 0-1 are the board's own header; write rows ${FIRST_FREE_ROW}-${DISPLAY_ROWS - 1} ` +
        `(up to ${DISPLAY_ROWS - FIRST_FREE_ROW} lines of ${DISPLAY_COLUMNS} ASCII characters; Turkish letters are folded, the rest is cut). Your chat answer is not shown there.`,
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          lines: { type: "array", minItems: 1, maxItems: DISPLAY_ROWS, items: { type: "string" } },
          start_row: { type: "integer", minimum: 0, maximum: DISPLAY_ROWS - 1, description: "Default 2." },
          clear: { type: "boolean", description: "Clear the rows below the text first. Default true." },
        },
        required: ["lines"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const start = typeof args.start_row === "number" ? args.start_row : FIRST_FREE_ROW;
      if (!Array.isArray(args.lines) || args.lines.length === 0) throw new ToolError("lines needs at least one line.");
      const lines = args.lines.map((line) => displayLine(String(line)));
      if (start + lines.length > DISPLAY_ROWS)
        throw new ToolError(
          `Rows ${start}-${start + lines.length - 1} do not fit: the OLED has rows 0-${DISPLAY_ROWS - 1}.`,
        );
      const clear = args.clear !== false;
      return {
        summary: `${named(device)} OLED from row ${start}${clear ? " (cleared)" : ""}: ${lines.join(" / ")}`,
        run: async () => {
          const reply = await ask(
            access,
            device,
            { type: "display", lines, start, clear },
            DISPLAY_TIMEOUT_MS,
          );
          return { ok: reply.ok === true, output: JSON.stringify({ ...reply, shown: lines }) };
        },
      };
    },
  };

  const wifi: DeviceTool = {
    definition: {
      name: "device_wifi",
      description:
        "A device's Wi-Fi. op: list (saved networks, current, signal) and scan (visible networks) only read; use <ssid> switches to a saved network (the board falls back to the others if it fails), add <ssid> <pass> saves a network, forget <ssid> drops a saved one, ap returns the name and password of the box's own network, ap_open (ESP 0.8.0) also opens that network for 10 minutes so someone at the box can join it and use its page.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: [...WIFI_OPS] },
          ssid: { type: "string", maxLength: 32 },
          pass: {
            type: "string",
            maxLength: 63,
            description: "For add: 8-63 characters, or empty for an open network.",
          },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (!(WIFI_OPS as readonly string[]).includes(op))
        throw new ToolError(`op is one of ${WIFI_OPS.join(", ")}.`);
      const ssid = optionalString(args, "ssid");
      if ((op === "use" || op === "add" || op === "forget") && !ssid)
        throw new ToolError(`${op} needs an ssid.`);
      const message: DeviceMessage = { type: "wifi", op, ...(ssid ? { ssid } : {}) };
      if (op === "add") message.pass = optionalString(args, "pass") ?? "";
      return {
        summary: `${named(device)} Wi-Fi: ${op}${ssid ? ` ${ssid}` : ""}`,
        run: async () => {
          const reply = await ask(access, device, message, op === "scan" ? 20_000 : COMMAND_TIMEOUT_MS);
          return { ok: reply.ok === true, output: JSON.stringify(reply) };
        },
      };
    },
  };

  const label: DeviceTool = {
    definition: {
      name: "device_label",
      description:
        "Key labeling on a listener box (ESP 0.8.0): matches a key of the air conditioner's remote to the bus frames it causes. " +
        "op press <key> opens a run before the key is pressed; then ask the owner to press that key once and what the AC's screen shows; op value <value> records the answer. " +
        "The box watches the bus for 35 s after the press and closes the run itself; it keeps, per frame family (first two bytes + length), the last clean frame before and the first different one after, with the changed bytes. " +
        "op state reads the open run (its live hint) and the last finished one; op log <after> reads stored runs; op cancel drops the open run. Nothing is sent on the bus. " +
        `Keys and their screen values: ${LABEL_KEYS.map((k) => `${k.key} (${k.values.join("/")})`).join("; ")}; any key may also get "${LABEL_NONE}" (no change on the screen). ` +
        "Finished runs, the ones made on the box's own page too, land in the device home's labels/labels.jsonl.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: [...LABEL_OPS] },
          key: { type: "string", enum: LABEL_KEYS.map((k) => k.key) },
          value: { type: "string", maxLength: 24 },
          after: { type: "integer", minimum: 0, description: "For log: runs numbered after this one." },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (!(LABEL_OPS as readonly string[]).includes(op))
        throw new ToolError(`op is one of ${LABEL_OPS.join(", ")}.`);
      const key = optionalString(args, "key");
      const value = optionalString(args, "value");
      if (op === "press" && !LABEL_KEYS.some((k) => k.key === key))
        throw new ToolError(`press needs a key: ${LABEL_KEYS.map((k) => k.key).join(", ")}.`);
      if (op === "value" && !value) throw new ToolError("value needs the value the screen shows.");
      const message: DeviceMessage = { type: "label", op };
      if (op === "press") message.key = key;
      if (op === "value") message.value = value;
      if (op === "log") {
        message.after = typeof args.after === "number" ? Math.max(0, Math.floor(args.after)) : 0;
        message.limit = 3;
      }
      return {
        summary: `${named(device)} labeling: ${op}${key ? ` ${key}` : ""}${value ? ` ${value}` : ""}`,
        run: async () => {
          const reply = await ask(access, device, message, op === "press" ? 20_000 : COMMAND_TIMEOUT_MS);
          return { ok: reply.ok === true, output: JSON.stringify(reply) };
        },
      };
    },
  };

  const watch: DeviceTool = {
    definition: {
      name: "device_watch",
      description:
        "The box's own watch over its STM32 and its fault codes (ESP 0.7.0+). op status (only reads): the ESP's view of the STM (board, alive, app version, uptime, reset cause, bootloader state, its stored last good app) and the active faults, each with what it means and where to look. " +
        "board {board: lg|mhi|toshiba|rf|vmi} tells the box which STM board it carries (STM updates are locked to it; the Boxes helper sets it by itself from the device's board kind); watch {on} and auto {on} turn the watch and its automatic restore on or off (off only for lab work on the STM's UART); restore puts the ESP's last good STM app back now (30-70 s). " +
        `Fault codes: ${Object.entries(FAULTS)
          .map(([code, f]) => `${code} ${f.title}`)
          .join("; ")}.`,
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: [...STM_WATCH_OPS] },
          on: { type: "boolean", description: "For watch and auto." },
          board: { type: "string", enum: ["lg", "mhi", "toshiba", "rf", "vmi"], description: "For board." },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (!(STM_WATCH_OPS as readonly string[]).includes(op))
        throw new ToolError(`op is one of ${STM_WATCH_OPS.join(", ")}.`);
      const message: DeviceMessage = { type: "stm_watch", op };
      if (op === "watch" || op === "auto") {
        if (typeof args.on !== "boolean") throw new ToolError(`${op} needs on: true or false.`);
        message.on = args.on;
      }
      if (op === "board") {
        const board = optionalString(args, "board");
        if (!board || !["lg", "mhi", "toshiba", "rf", "vmi"].includes(board))
          throw new ToolError("board needs board: lg, mhi, toshiba, rf or vmi.");
        message.board = board;
      }
      return {
        summary: `${named(device)} STM watch: ${op}${message.board ? ` ${String(message.board)}` : ""}${typeof message.on === "boolean" ? (message.on ? " on" : " off") : ""}`,
        run: async () => {
          const reply = await ask(access, device, message, op === "restore" ? 120_000 : COMMAND_TIMEOUT_MS);
          const faults = Array.isArray(reply.faults) ? (reply.faults as Record<string, unknown>[]) : [];
          const explained = faults.map((f) => {
            const info = FAULTS[String(f.code)];
            return info ? { ...f, means: info.title, look_at: info.hint } : f;
          });
          return { ok: reply.ok === true, output: JSON.stringify({ ...reply, faults: explained }) };
        },
      };
    },
  };

  const arm: DeviceTool = {
    definition: {
      name: "device_arm",
      description:
        "The arm of an arm-and-camera box (Feetech bus servos). op: status (per joint angle, load, torque, the running motion) and poses (saved poses) only read. " +
        "move {deg: [per joint, null = stay] | pose, speed?}, seq {steps: [{deg|pose, speed?, acc?, stop_load?, wait_ms?, timeout_ms?}]}, stop, torque {on, joint?}, " +
        "scan {from, to}, cfg {ids?, overload?, speed?}, limits {joint, lo, hi}, pose_save {name}, pose_del {name} change the arm. Angles are degrees, 0 = servo centre.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: [...ARM_OPS] },
          deg: { type: "array", items: { type: ["number", "null"] }, maxItems: 8 },
          pose: { type: "string" },
          speed: { type: "number" },
          steps: { type: "array", items: { type: "object" }, maxItems: 32 },
          on: { type: "boolean" },
          joint: { type: "integer" },
          lo: { type: "number" },
          hi: { type: "number" },
          from: { type: "integer" },
          to: { type: "integer" },
          ids: { type: "array", items: { type: "integer" }, maxItems: 8 },
          overload: { type: "number" },
          name: { type: "string" },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (!(ARM_OPS as readonly string[]).includes(op))
        throw new ToolError(`op is one of ${ARM_OPS.join(", ")}.`);
      const { device: _device, ...fields } = args;
      return {
        summary: `${named(device)} arm: ${op} ${JSON.stringify({ ...fields, op: undefined })}`,
        run: async () => {
          const reply = await ask(
            access,
            device,
            { ...fields, type: "arm", op },
            op === "scan" ? 30_000 : COMMAND_TIMEOUT_MS,
          );
          return { ok: reply.ok === true, output: JSON.stringify(reply) };
        },
      };
    },
  };

  const camera: DeviceTool = {
    definition: {
      name: "device_camera",
      description: `Take a photo with an arm-and-camera box and save it as a JPEG file; returns its path, size and SHA-256 (open the path to look at it). Resolution ${CAMERA_RESOLUTIONS.join("/")} (default VGA), quality 4-63 (smaller is better, default 12). Changes nothing.`,
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          resolution: { type: "string", enum: [...CAMERA_RESOLUTIONS] },
          quality: { type: "integer", minimum: 4, maximum: 63 },
        },
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const resolution = optionalString(args, "resolution");
      const quality = typeof args.quality === "number" ? args.quality : undefined;
      return {
        summary: `Photo from ${named(device)}`,
        run: async () => {
          const photo = await access.camera(device.id, {
            ...(resolution ? { resolution } : {}),
            ...(quality ? { quality } : {}),
          });
          return { ok: true, output: JSON.stringify(photo) };
        },
      };
    },
  };

  const firmware: DeviceTool = {
    definition: {
      name: "device_firmware",
      description:
        "Firmware of a device. op: releases (signed images in the releases folder that fit the device) and status (the running or last update) only read. " +
        "start {kind: esp | stm | stm-boot, path, version?} updates the ESP32 (signed OTA, rolls back by itself if the new image never reaches the cloud), the STM32 app (health-checked; the last good app goes back on failure) or the STM32 bootloader (backed up first; a failure during the copy can need a cable). After start, poll status.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: ["releases", "status", "start"] },
          kind: { type: "string", enum: ["esp", "stm", "stm-boot"] },
          path: {
            type: "string",
            description: "The .bin; its .manifest.json beside it is used when there is one.",
          },
          version: {
            type: "string",
            description: "Only for an image without a manifest, which is signed here with the firmware signing key.",
          },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args, { root }) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (op === "releases" || op === "status")
        return {
          summary: `${named(device)} firmware ${op}`,
          run: async () => ({
            ok: true,
            output: JSON.stringify(
              op === "releases" ? access.releases(device.id) : (access.job(device.id) ?? null),
            ),
          }),
        };
      if (op !== "start") throw new ToolError("op is releases, status or start.");
      const kind = stringArg(args, "kind");
      if (kind !== "esp" && kind !== "stm" && kind !== "stm-boot")
        throw new ToolError("kind is esp, stm or stm-boot.");
      // A relative path starts at the agent's working directory, not the daemon's.
      const given = stringArg(args, "path");
      const path = isAbsolute(given) ? given : absolutePath(root, given);
      const version = optionalString(args, "version");
      return {
        summary: `${named(device)}: install ${kind} ${version ?? ""} from ${path}`,
        run: async () => {
          await access.firmware({ deviceId: device.id, kind, path, ...(version ? { version } : {}) });
          return { ok: true, output: JSON.stringify({ started: true, job: access.job(device.id) }) };
        },
      };
    },
  };

  const add: DeviceTool = {
    definition: {
      name: "device_add",
      description:
        "Add ESP devices to the Boxes plugin, so the other device_* tools reach them. " +
        "op import {path}: every device of a devices.json; path is the file or the project folder (its devices.json, private/devices.json … is found). Devices already added get their key and names updated; the keys go to the credential store and are never shown. " +
        "op new {label, id?}: a new device with a random key for a board that has none yet; the key is returned once, to put into the board's firmware config.",
      parameters: {
        type: "object",
        properties: {
          op: { type: "string", enum: ["import", "new"] },
          path: { type: "string", description: "import: the devices.json or the folder that holds it." },
          label: { type: "string", description: "new: the device's name." },
          id: { type: "string", description: "new: its id; a new fa-xxxxxxxx when left out." },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args, { root }) {
      const op = stringArg(args, "op");
      if (op === "import") {
        const file = await devicesFile(absolutePath(root, stringArg(args, "path")));
        return {
          summary: `Add the devices of ${file}`,
          run: async () => {
            const ids = await access.import(file);
            const added = access.list().filter((device) => ids.includes(device.id));
            return { ok: true, output: JSON.stringify({ file, added }) };
          },
        };
      }
      if (op !== "new") throw new ToolError("op is import or new.");
      const label = stringArg(args, "label").trim();
      if (label === "") throw new ToolError("label is empty.");
      const id = optionalString(args, "id");
      return {
        summary: `Add a new device "${label}"${id ? ` (${id})` : ""} with a new key`,
        run: async () => {
          const created = await access.generate({ label, ...(id ? { deviceId: id } : {}) });
          return {
            ok: true,
            output: JSON.stringify({
              ...created,
              note: "The key is shown only now; put it into the board's firmware config.",
            }),
          };
        },
      };
    },
  };

  const notes: DeviceTool = {
    definition: {
      name: "device_notes",
      description:
        "The device's notebook: one living Markdown document about this board (NOTES.md in its home folder) that every agent and the user can read. Keep in it what you learn (how the board behaves, what you tried, open questions); put each protocol you work out on a protocol card too. op read returns it; op write replaces it whole, so include what you keep.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: ["read", "write"] },
          text: { type: "string", description: "write: the whole notebook in Markdown." },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (op === "read")
        return {
          summary: `${named(device)} notebook`,
          run: async () => {
            const { text, revision } = access.notes(device.id);
            return { ok: true, output: text.trim() ? text : `The notebook is empty (revision ${revision}).` };
          },
        };
      if (op !== "write") throw new ToolError("op is read or write.");
      const text = stringArg(args, "text");
      return {
        summary: `${named(device)}: write the notebook (${text.length} characters)`,
        run: async () => ({
          ok: true,
          output: `Notebook saved (revision ${access.writeNotes(device.id, text)}).`,
        }),
      };
    },
  };

  const evidenceSchema = {
    type: "array",
    description: "What shows it is true; needed for verified.",
    items: {
      type: "object",
      properties: {
        kind: { type: "string", enum: ["bus", "camera", "owner", "other"] },
        detail: {
          type: "string",
          description: "The unit's answer frame, the photo's path, the owner's words, the tool result.",
        },
      },
      required: ["kind", "detail"],
    },
  };
  const commandSchema = {
    type: "object",
    description: "One command: what it does and a frame that does it.",
    properties: {
      name: { type: "string", description: "Power on, Set temperature…" },
      meaning: { type: "string", description: "What it does on the unit." },
      direction: { type: "string", enum: ["to_unit", "from_unit", "both"] },
      frame: { type: "string", description: "An example frame, as hex." },
      params: { type: "string", description: "Its parameters and values: mode=cool, temp=24." },
      status: { type: "string", enum: ["guess", "verified"] },
      evidence: evidenceSchema,
    },
    required: ["name", "meaning", "status"],
  };
  const fieldSchema = {
    type: "object",
    description: "One field of the frame and what its values mean.",
    properties: {
      byte: { type: "string", description: "3, or a range 3-4." },
      bits: { type: "string", description: "0-4; the whole byte when absent." },
      name: { type: "string" },
      values: { type: "string", description: "Its values and their meaning: 0x10=16 … 0x1E=30." },
      unit: { type: "string" },
      status: { type: "string", enum: ["guess", "verified"] },
      evidence: evidenceSchema,
    },
    required: ["byte", "name", "values", "status"],
  };
  const card: DeviceTool = {
    definition: {
      name: "protocol_card",
      description:
        "The device's protocol cards: one per protocol you work out (an air conditioner's RF or IR frames, a bus), with what is known so far, kept as Markdown, Excel and JSON in the device's protocols/ for the software that will use it. " +
        "op list returns them. op save adds a card, or updates the card with id (commands and fields left out stay as they are). " +
        "op command {id, command} and op field {id, field} write one finding into card id at once (the same name replaces it): write each one the moment you find it, as a guess, and save it again as verified once you have proof (the unit's answer on the bus, a camera photo, the owner's word) in evidence. " +
        "Verified needs evidence; confidence confirmed needs commands that are all verified.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: ["list", "save", "command", "field"] },
          id: { type: "string", description: "command, field: the card's id." },
          command: commandSchema,
          field: fieldSchema,
          card: {
            type: "object",
            description: "save: the card; give id to update an existing one.",
            properties: {
              id: { type: "string" },
              title: { type: "string" },
              medium: { type: "string", description: "rf, ir, bus, uart, …" },
              brand: { type: "string" },
              model: { type: "string" },
              frequency: { type: "string" },
              encoding: { type: "string" },
              layout: { type: "string", description: "The frame layout: fields, lengths, order." },
              checksum: { type: "string" },
              examples: { type: "array", items: { type: "string" }, description: "Captured frames." },
              commands: { type: "array", items: commandSchema },
              fields: { type: "array", items: fieldSchema },
              confidence: { type: "string", enum: ["guess", "partial", "confirmed"] },
              notes: { type: "string" },
            },
            required: ["title", "confidence"],
          },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (op === "list")
        return {
          summary: `${named(device)} protocol cards`,
          run: async () => ({ ok: true, output: JSON.stringify(access.cards(device.id)) }),
        };
      if (op === "command" || op === "field") {
        const cardId = stringArg(args, "id");
        let found: { command: ProtocolCommand } | { field: ProtocolField };
        let written: ProtocolCommand | ProtocolField;
        if (op === "command") {
          const command = finding<ProtocolCommand>(protocolCommandRule, args.command, "command");
          found = { command };
          written = command;
        } else {
          const field = finding<ProtocolField>(protocolFieldRule, args.field, "field");
          found = { field };
          written = field;
        }
        return {
          summary: `${named(device)}: ${op} "${written.name}" (${written.status}) on card ${cardId}`,
          run: async () => {
            const saved = access.saveFinding(device.id, cardId, found);
            return {
              ok: true,
              output: `Saved to card ${saved.id}: ${saved.commands?.length ?? 0} commands, ${saved.fields?.length ?? 0} fields, ${saved.confidence}.`,
            };
          },
        };
      }
      if (op !== "save") throw new ToolError("op is list, save, command or field.");
      const raw = args.card;
      if (typeof raw !== "object" || raw === null) throw new ToolError("card is required to save.");
      const input = raw as Record<string, unknown>;
      const text = (key: string) =>
        typeof input[key] === "string" ? (input[key] as string).trim() : undefined;
      const title = text("title");
      if (!title) throw new ToolError("card.title is required.");
      const confidence = text("confidence");
      if (confidence !== "guess" && confidence !== "partial" && confidence !== "confirmed")
        throw new ToolError("card.confidence is guess, partial or confirmed.");
      const examples = Array.isArray(input.examples)
        ? input.examples.filter((example): example is string => typeof example === "string")
        : [];
      const fields: ProtocolCardInput = { title, confidence, examples };
      for (const key of [
        "id",
        "medium",
        "brand",
        "model",
        "frequency",
        "encoding",
        "layout",
        "checksum",
        "notes",
      ] as const) {
        const value = text(key);
        if (value) fields[key] = value;
      }
      if (input.commands !== undefined) {
        if (!Array.isArray(input.commands)) throw new ToolError("card.commands is a list.");
        fields.commands = input.commands.map((c, i) =>
          finding<ProtocolCommand>(protocolCommandRule, c, `card.commands[${i}]`),
        );
      }
      if (input.fields !== undefined) {
        if (!Array.isArray(input.fields)) throw new ToolError("card.fields is a list.");
        fields.fields = input.fields.map((f, i) =>
          finding<ProtocolField>(protocolFieldRule, f, `card.fields[${i}]`),
        );
      }
      return {
        summary: `${named(device)}: ${fields.id ? "update" : "add"} protocol card "${title}"`,
        run: async () => ({ ok: true, output: JSON.stringify(access.saveCard(device.id, fields)) }),
      };
    },
  };

  const sheet: DeviceTool = {
    definition: {
      name: "device_sheet",
      description:
        "Writes an Excel workbook (.xlsx) into the device's home folder: decoded frames byte by byte, measurements, test results, a comparison. Each sheet is a name and rows; the first row is the header (bold, frozen). path is relative to the home (a bare name goes to reports/); an existing file is replaced. Protocol cards get their own sheets by themselves (protocol_card).",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          path: { type: "string", description: "e.g. rf-frames.xlsx or protocols/bus-timing.xlsx" },
          sheets: {
            type: "array",
            items: {
              type: "object",
              properties: {
                name: { type: "string" },
                rows: {
                  type: "array",
                  items: { type: "array", items: { type: ["string", "number", "boolean", "null"] } },
                },
              },
              required: ["name", "rows"],
              additionalProperties: false,
            },
          },
        },
        required: ["path", "sheets"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const path = stringArg(args, "path").trim();
      const raw = args.sheets;
      if (!Array.isArray(raw) || raw.length === 0) throw new ToolError("sheets needs at least one sheet.");
      const sheets: DeviceSheet[] = raw.map((item, index) => {
        const entry = item as { name?: unknown; rows?: unknown };
        if (!Array.isArray(entry.rows) || !entry.rows.every((row) => Array.isArray(row)))
          throw new ToolError(`Sheet ${index + 1}: rows is a list of rows, each a list of cells.`);
        return {
          name: typeof entry.name === "string" ? entry.name : `Sheet${index + 1}`,
          rows: entry.rows as DeviceSheet["rows"],
        };
      });
      const cells = sheets.reduce((sum, s) => sum + s.rows.reduce((n, row) => n + row.length, 0), 0);
      return {
        summary: `${named(device)}: write ${path} (${sheets.length} sheet${sheets.length === 1 ? "" : "s"}, ${cells} cells)`,
        run: async () => ({ ok: true, output: `Written to ${access.writeSheet(device.id, path, sheets)}.` }),
      };
    },
  };

  const serial: DeviceTool = {
    definition: {
      name: "device_serial",
      description:
        "The board's USB serial port on this computer. op ports lists the computer's serial ports (ESP ones marked, with the device linked to each); link ties the device to a port (port omitted: unlinks); identify finds the board on each unlinked ESP port by resetting it and watching which device comes online (boards reboot, takes up to a minute per port); read returns the last lines the board printed (lines, default 200; filter: text to look for); send writes a line to it; reset reboots it through the port. Every line is kept in the device home's serial/ folder.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: ["ports", "link", "identify", "read", "send", "reset"] },
          port: { type: "string", description: "link: COM8, /dev/ttyACM0…" },
          lines: { type: "integer", description: "read: how many of the last lines." },
          filter: { type: "string", description: "read: only lines containing this." },
          text: { type: "string", description: "send: the line (a newline is added)." },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const usb = access.usb;
      const op = stringArg(args, "op");
      if (op === "ports")
        return {
          summary: "serial ports",
          run: async () => {
            const ports = await usb.ports();
            const esptool = await usb.esptool();
            return {
              ok: true,
              output: JSON.stringify(
                { ports, esptool: esptool ?? "not installed (device_flash needs it)" },
                null,
                1,
              ),
            };
          },
        };
      if (op === "identify")
        return {
          summary: "identify the boards on USB (they reboot)",
          run: async () => {
            const found = await usb.identify();
            return {
              ok: true,
              output:
                found.length > 0
                  ? `Linked: ${found.map((f) => `${f.deviceId} on ${f.port}`).join(", ")}.`
                  : "No board came online after its reset; link the ports by hand (op link).",
            };
          },
        };
      const device = resolve(args);
      switch (op) {
        case "link": {
          const port = optionalString(args, "port")?.trim() || undefined;
          return {
            summary: `${named(device)}: ${port ? `link to ${port}` : "unlink its serial port"}`,
            run: async () => {
              usb.link(device.id, port);
              return {
                ok: true,
                output: port ? `${named(device)} is linked to ${port}; it is read from now on.` : "Unlinked.",
              };
            },
          };
        }
        case "read": {
          const count = typeof args.lines === "number" && args.lines > 0 ? Math.min(args.lines, 1000) : 200;
          const filter = optionalString(args, "filter");
          return {
            summary: `${named(device)}: last ${count} serial lines${filter ? ` with "${filter}"` : ""}`,
            run: async () => {
              const lines = usb.read(device.id, count, filter);
              if (lines.length === 0)
                return { ok: true, output: "Nothing printed yet (or no port is linked: op link or identify)." };
              const mark = { rx: "<", tx: ">", note: "#" } as Record<string, string>;
              return {
                ok: true,
                output: lines.map((l) => `${l.at.slice(11, 23)} ${mark[l.kind] ?? "?"} ${l.text}`).join("\n"),
              };
            },
          };
        }
        case "send": {
          const text = stringArg(args, "text");
          return {
            summary: `${named(device)}: send "${text.slice(0, 80)}" over serial`,
            run: async () => {
              usb.send(device.id, text);
              return { ok: true, output: "Sent. Read the answer with op read in a moment." };
            },
          };
        }
        case "reset":
          return {
            summary: `${named(device)}: reset through its serial port`,
            run: async () => {
              usb.reset(device.id);
              return { ok: true, output: "Reset. Its boot output comes in op read." };
            },
          };
        default:
          throw new ToolError("op is ports, link, identify, read, send or reset.");
      }
    },
  };

  const flash: DeviceTool = {
    definition: {
      name: "device_flash",
      description:
        "Writes an image to the board over USB with esptool (write_flash), from this computer: the board must be linked to its serial port (device_serial). offset is hex: 0x10000 for an ESP-IDF app image, 0x0 for a merged image (bootloader, partitions and app). The monitor pauses meanwhile; progress shows in the serial stream, and a copy of the image goes to the device home's firmware/. Needs esptool on the computer (device_serial op ports says).",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          image: { type: "string", description: "Path of the .bin on this computer." },
          offset: { type: "string", description: "Hex flash address, e.g. 0x10000 or 0x0." },
        },
        required: ["image", "offset"],
        additionalProperties: false,
      },
    },
    async prepare(args, { root }) {
      const device = resolve(args);
      const image = absolutePath(root, stringArg(args, "image").trim());
      const offset = stringArg(args, "offset").trim();
      return {
        summary: `${named(device)}: flash ${image} at ${offset} over USB`,
        run: async () => ({
          ok: true,
          output: `Flashed.\n${await access.usb.flash(device.id, image, offset)}`,
        }),
      };
    },
  };

  const feed: DeviceTool = {
    definition: {
      name: "device_feed",
      description:
        "The device's cameras on the network (an ESP32-CAM's stream or snapshot address, set up by the user): op list names them; op snapshot keeps one frame of camera (its number from list) in the device home's camera/ and returns its path, which opens as a picture. The board's own camera over MQTT is device_camera.",
      parameters: {
        type: "object",
        properties: {
          device: deviceParameter,
          op: { type: "string", enum: ["list", "snapshot"] },
          camera: { type: "integer", description: "snapshot: the camera's number from list (0 first)." },
        },
        required: ["op"],
        additionalProperties: false,
      },
    },
    async prepare(args) {
      const device = resolve(args);
      const op = stringArg(args, "op");
      if (op === "list")
        return {
          summary: `${named(device)}: cameras`,
          run: async () => {
            const cameras = access.feeds.list(device.id);
            return {
              ok: true,
              output:
                cameras.length === 0
                  ? 'No camera is set up on this device (the user lists them under "cameras" in its home\'s .box/device.json).'
                  : cameras.map((c, i) => `${i}: ${c.name} (${c.kind}) ${c.url}`).join("\n"),
            };
          },
        };
      if (op !== "snapshot") throw new ToolError("op is list or snapshot.");
      const index = typeof args.camera === "number" ? args.camera : 0;
      return {
        summary: `${named(device)}: keep a frame of camera ${index}`,
        run: async () => ({ ok: true, output: `Kept: ${await access.feeds.snapshot(device.id, index)}` }),
      };
    },
  };

  return [
    feed,
    list,
    add,
    status,
    command,
    display,
    wifi,
    label,
    watch,
    arm,
    camera,
    firmware,
    notes,
    card,
    sheet,
    serial,
    flash,
  ];
}

/** How the tools are meant to be used: the MCP server's instructions. */
export const DEVICE_RULES = [
  "- When the user wants a device added, add it yourself with device_add (import a project's devices.json, or new for a board without a key) instead of telling them to do it by hand.",
  "- The device_* tools reach the user's ESP devices over the internet. Read a device before changing it, say what you changed and what it answered, and never change a device the user did not ask about. Start a firmware update only when the user asked for that update.",
  "- A box (ESP 0.7.0+) reports its own fault codes (F01 STM silent, F02 STM held in its bootloader, …) in device_status and as fault events; device_watch status explains each and says where to look. The ESP restores a failed STM app by itself; check device_watch before you restore by hand.",
  "- Keep what you learn about a board in its notebook (device_notes) and each protocol you work out on a protocol card (protocol_card); other agents and the user read them.",
];

/** A tool as the MCP server offers it. */
export interface ServedTool {
  name: string;
  description: string;
  /** The JSON Schema of its arguments. */
  parameters: Record<string, unknown>;
  /** Runs one call; never rejects: a call that cannot work comes back as a failed outcome with the reason. */
  call(args: ToolArgs, context: ToolContext): Promise<ToolOutcome>;
}

/** The tools ready to be called; `said` gets each call's one-line summary before it runs (the daemon's log). */
export function servedTools(
  access: DeviceAccess & DeviceHomeAccess,
  said: (tool: string, summary: string) => void = () => {},
): ServedTool[] {
  return deviceTools(access).map((tool) => ({
    name: tool.definition.name,
    description: tool.definition.description,
    parameters: tool.definition.parameters,
    async call(args, context) {
      try {
        const prepared = await tool.prepare(args, context);
        said(tool.definition.name, prepared.summary);
        return await prepared.run();
      } catch (error) {
        return { ok: false, output: errorText(error) };
      }
    },
  }));
}
