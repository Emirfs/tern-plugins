/**
 * What the helper's parts hand each other: a box as the daemon keeps and shows it, the typed requests a person
 * sends a board, protocol cards. Plain types, with hand-written checks for what arrives from outside (an `/rpc`
 * body, a tool's arguments, a card file in a home).
 */
import { ARM_OPS, type BoardKind, LABEL_OPS, STM_WATCH_OPS, WIFI_OPS } from "./devices/index.ts";
import { RequestError } from "./errors.ts";

export type { BoardKind };

/** The last full status read (`STATUS` and `STM STATUS`), as the board answered. */
export interface DeviceStatusSnapshot {
  at: string;
  esp: Record<string, unknown>;
  /** Absent on the arm box, which has no STM32. */
  stm?: Record<string, unknown>;
  /** Why the STM32 did not answer (in its bootloader, timed out). */
  stmError?: string;
}

/** A fault the box reports itself (ESP 0.7.0+); `devices/fieldai.ts` has their titles. */
export interface DeviceFault {
  /** "F01" … */
  code: string;
  name: string;
  /** When it was first seen active (or the box's own count of seconds, turned into a time). */
  since?: string;
  count?: number;
  detail?: string;
}

/** What the board said about itself in its last `online` or `heartbeat` event, and the last status read. */
export interface DeviceInfo {
  firmware?: string;
  ssid?: string;
  rssi?: number;
  ip?: string;
  uptimeMs?: number;
  /** Boots since it was flashed, and why it last reset (ESP ROM and IDF reason codes). */
  bootCount?: number;
  romReset?: number;
  idfReset?: number;
  /** A computer is on its USB port. */
  usbHost?: boolean;
  /** A new ESP image runs but has not been confirmed yet. */
  pendingVerify?: boolean;
  /** The image it rolled back from, as its last `online` said. */
  rolledBack?: string;
  status?: DeviceStatusSnapshot;
  /** Its active faults; absent on older firmware, empty when all is well. */
  faults?: DeviceFault[];
  /** The ESP's own view of its STM32 (ESP 0.7.0+, the STM watch). */
  stm?: Record<string, unknown>;
}

/** One box in `devices.json`. Its key is never here: it lives in the credential store. */
export interface DeviceRow {
  /** The board's id: its MQTT topics are `fieldai/<id>/up|down`. */
  id: string;
  label: string;
  aliases: string[];
  board?: BoardKind;
  createdAt: string;
  /** An authenticated message from it arrived within the last 150 s. */
  online: boolean;
  lastSeenAt?: string;
  info?: DeviceInfo;
}

/** ESP firmware, the STM32 app, or the STM32's bootloader. */
export type FirmwareKind = "esp" | "stm" | "stm-boot";

/** A firmware update running on a box, or the last one that ended (until the next starts). */
export interface DeviceJob {
  kind: FirmwareKind;
  target: string;
  version: string;
  state: "running" | "done" | "failed";
  /** begin, upload, reboot, confirm, enter, flash, health, backup, stage, check, protect, boot_test, restore */
  stage: string;
  done?: number;
  total?: number;
  note?: string;
  startedAt: string;
  finishedAt?: string;
  error?: string;
  /** On failure: whether the last good image went back (`restored`) or the board needs a cable (`manualSwdRequired`). */
  detail?: Record<string, unknown>;
}

/** A signed image with its `.manifest.json` in the releases folder. */
export interface FirmwareRelease {
  kind: FirmwareKind;
  target: string;
  version: string;
  size: number;
  path: string;
}

/**
 * Something a box did: `online`, `heartbeat`, `usb_host` (or a newer firmware's event) from the board,
 * `offline` from the watchdog when it stayed silent, `firmware` when an update ended. `data` is the event's
 * fields as the board sent them.
 */
export interface DeviceEvent {
  name: string;
  at: string;
  data: Record<string, unknown>;
}

/** A saved photo from a box's camera. */
export interface DevicePhoto {
  path: string;
  width: number;
  height: number;
  size: number;
  sha256: string;
  at: string;
}

/** A camera of a box on the local network: an MJPEG stream or a snapshot address. */
export interface CameraFeed {
  name: string;
  url: string;
  kind: "stream" | "snapshot";
}

/** A serial port of this computer. */
export interface UsbPort {
  /** `COM8`, `/dev/ttyACM0`. */
  port: string;
  description?: string;
  /** USB vendor and product ids, four hex digits each. */
  vid?: string;
  pid?: string;
  /** Its USB ids are an ESP board's (Espressif's own USB, CP210x, CH340, FTDI). */
  esp: boolean;
  /** The box linked to it. */
  deviceId?: string;
  /** It is being read now. */
  open: boolean;
}

/** One line on a board's serial port: what it printed, what was sent to it, or a note of the helper's. */
export interface SerialLine {
  at: string;
  text: string;
  kind: "rx" | "tx" | "note";
}

/**
 * The requests a person sends a board besides command lines (the device firmware's request types): the OLED,
 * Wi-Fi, the arm, key labeling, the camera's state, the OTA slot, the ESP's last good STM image and its STM
 * watch. Firmware transfers and photos have their own operations.
 */
export type DeviceRequestMessage =
  | { type: "display"; lines: string[]; start?: number; clear?: boolean }
  | { type: "wifi"; op: (typeof WIFI_OPS)[number]; ssid?: string; pass?: string }
  | ({ type: "arm"; op: (typeof ARM_OPS)[number] } & Record<string, unknown>)
  | { type: "label"; op: (typeof LABEL_OPS)[number]; key?: string; value?: string; after?: number; limit?: number }
  | { type: "cam"; op: "info" }
  | { type: "ota_status" }
  | { type: "stm_bl"; op: "good" }
  | { type: "stm_watch"; op: (typeof STM_WATCH_OPS)[number]; on?: boolean; board?: "lg" | "mhi" | "toshiba" | "rf" | "vmi" };

/** What shows a finding is true: the unit's answer on the bus, a camera photo, the owner's word, or else. */
export interface FindingEvidence {
  kind: "bus" | "camera" | "owner" | "other";
  /** The frame, the photo's path, the owner's words, the tool result. */
  detail: string;
}

/** One command of a protocol: what it does and a frame that does it. */
export interface ProtocolCommand {
  name: string;
  meaning: string;
  /** to_unit: the board sends it · from_unit: the unit sends it · both. */
  direction?: "to_unit" | "from_unit" | "both";
  /** An example frame, as hex. */
  frame?: string;
  params?: string;
  /** Written at once as a guess, verified once it has proof. */
  status: "guess" | "verified";
  evidence?: FindingEvidence[];
}

/** One field of a protocol's frame: where it sits and what its values mean. */
export interface ProtocolField {
  /** "3", or a range "3-4". */
  byte: string;
  /** "0-4"; the whole byte when absent. */
  bits?: string;
  name: string;
  values: string;
  unit?: string;
  status: "guess" | "verified";
  evidence?: FindingEvidence[];
}

/** One protocol worked out on a box (an air conditioner's RF frames, a bus): what is known so far. */
export interface ProtocolCard {
  id: string;
  deviceId: string;
  title: string;
  /** rf, ir, bus, uart, … */
  medium?: string;
  brand?: string;
  model?: string;
  frequency?: string;
  encoding?: string;
  /** The frame layout: fields, lengths, order. */
  layout?: string;
  checksum?: string;
  /** Captured frames, as hex or the board's own text. */
  examples: string[];
  commands?: ProtocolCommand[];
  fields?: ProtocolField[];
  /** `confirmed` only with commands that are all verified. */
  confidence: "guess" | "partial" | "confirmed";
  notes?: string;
  updatedAt: string;
}

/** What an agent writes into a protocol card; the helper adds the box, the time and a new id. */
export type ProtocolCardInput = Omit<ProtocolCard, "deviceId" | "updatedAt" | "id"> & { id?: string };

/** The longest device notebook that is kept. */
export const DEVICE_NOTES_CHARS = 200_000;

// Checks.

interface Issue {
  path: string;
  message: string;
}
type Result = { ok: true; value: unknown } | { ok: false; issues: Issue[] };
/** A check of one value: the value as it is kept (trimmed, unknown keys dropped) or what is wrong with it. */
export type Rule = (value: unknown) => Result;

const good = (value: unknown): Result => ({ ok: true, value });
const bad = (message: string): Result => ({ ok: false, issues: [{ path: "", message }] });
const under = (key: string, issues: Issue[]): Issue[] =>
  issues.map((issue) => ({
    path: issue.path === "" ? key : issue.path.startsWith("[") ? `${key}${issue.path}` : `${key}.${issue.path}`,
    message: issue.message,
  }));

const text =
  (options: { min?: number; max?: number; trim?: boolean } = {}): Rule =>
  (value) => {
    if (typeof value !== "string") return bad("must be text");
    const kept = options.trim ? value.trim() : value;
    if (kept.length < (options.min ?? 0))
      return bad(options.min === 1 ? "must not be empty" : `needs at least ${options.min} characters`);
    if (options.max !== undefined && kept.length > options.max)
      return bad(`is longer than ${options.max} characters`);
    return good(kept);
  };

const oneOf =
  (choices: readonly string[]): Rule =>
  (value) =>
    typeof value === "string" && choices.includes(value) ? good(value) : bad(`must be one of ${choices.join(", ")}`);

const finite: Rule = (value) =>
  typeof value === "number" && Number.isFinite(value) ? good(value) : bad("must be a number");

const whole =
  (min?: number, max?: number): Rule =>
  (value) => {
    if (typeof value !== "number" || !Number.isInteger(value)) return bad("must be a whole number");
    if (min !== undefined && value < min) return bad(`must be at least ${min}`);
    if (max !== undefined && value > max) return bad(`must be at most ${max}`);
    return good(value);
  };

const flag: Rule = (value) => (typeof value === "boolean" ? good(value) : bad("must be true or false"));

const orNull =
  (rule: Rule): Rule =>
  (value) =>
    value === null ? good(null) : rule(value);

const anyObject: Rule = (value) =>
  typeof value === "object" && value !== null && !Array.isArray(value) ? good(value) : bad("must be an object");

const listOf =
  (item: Rule, options: { min?: number; max?: number } = {}): Rule =>
  (value) => {
    if (!Array.isArray(value)) return bad("must be a list");
    if (value.length < (options.min ?? 0)) return bad(`needs at least ${options.min} item(s)`);
    if (options.max !== undefined && value.length > options.max) return bad(`has more than ${options.max} items`);
    const kept: unknown[] = [];
    const issues: Issue[] = [];
    value.forEach((entry, index) => {
      const result = item(entry);
      if (result.ok) kept.push(result.value);
      else issues.push(...under(`[${index}]`, result.issues));
    });
    return issues.length > 0 ? { ok: false, issues } : good(kept);
  };

/** An object with these keys, `[rule, "required"]` for one that must be there; keys it does not name are dropped. */
const shape =
  (fields: Record<string, Rule | [Rule, "required"]>): Rule =>
  (value) => {
    if (typeof value !== "object" || value === null || Array.isArray(value)) return bad("must be an object");
    const kept: Record<string, unknown> = {};
    const issues: Issue[] = [];
    for (const [key, field] of Object.entries(fields)) {
      const [rule, required] = Array.isArray(field) ? field : [field, undefined];
      const entry = (value as Record<string, unknown>)[key];
      if (entry === undefined) {
        if (required) issues.push({ path: key, message: "is required" });
        continue;
      }
      const result = rule(entry);
      if (result.ok) kept[key] = result.value;
      else issues.push(...under(key, result.issues));
    }
    return issues.length > 0 ? { ok: false, issues } : good(kept);
  };

/** The checked value, or an error that names every wrong field: `command.name: must not be empty; …`. */
export function checked<T>(
  rule: Rule,
  value: unknown,
  name: string,
  failure: new (message: string) => Error = RequestError,
): T {
  const result = rule(value);
  if (result.ok) return result.value as T;
  throw new failure(result.issues.map((issue) => `${under(name, [issue])[0]?.path}: ${issue.message}`).join("; "));
}

const REQUESTS: Record<string, Rule> = {
  display: shape({
    lines: [listOf(text(), { min: 1, max: 8 }), "required"],
    start: whole(0, 7),
    clear: flag,
  }),
  wifi: shape({
    op: [oneOf(WIFI_OPS), "required"],
    ssid: text({ min: 1, max: 32 }),
    pass: text({ max: 63 }),
  }),
  arm: shape({
    op: [oneOf(ARM_OPS), "required"],
    deg: listOf(orNull(finite), { max: 8 }),
    pose: text({ max: 15 }),
    speed: finite,
    acc: finite,
    stop_load: finite,
    wait_ms: finite,
    timeout_ms: finite,
    steps: listOf(anyObject, { max: 32 }),
    from: whole(),
    to: whole(),
    ids: listOf(whole(), { max: 8 }),
    overload: finite,
    joint: whole(),
    lo: finite,
    hi: finite,
    on: flag,
    name: text({ max: 15 }),
  }),
  label: shape({
    op: [oneOf(LABEL_OPS), "required"],
    key: text({ min: 1, max: 16 }),
    value: text({ min: 1, max: 24 }),
    after: whole(0),
    limit: whole(1, 5),
  }),
  cam: shape({ op: [oneOf(["info"]), "required"] }),
  ota_status: shape({}),
  stm_bl: shape({ op: [oneOf(["good"]), "required"] }),
  stm_watch: shape({
    op: [oneOf(STM_WATCH_OPS), "required"],
    on: flag,
    board: oneOf(["lg", "mhi", "toshiba", "rf", "vmi"]),
  }),
};

/** One typed request to a board, checked before anything is sent. */
export function requestMessage(value: unknown): DeviceRequestMessage {
  const type = typeof value === "object" && value !== null && "type" in value ? value.type : undefined;
  const rule = typeof type === "string" && Object.hasOwn(REQUESTS, type) ? REQUESTS[type] : undefined;
  if (!rule) throw new RequestError(`message.type must be one of ${Object.keys(REQUESTS).join(", ")}.`);
  return { ...checked<Record<string, unknown>>(rule, value, "message"), type } as DeviceRequestMessage;
}

const STATUS = oneOf(["guess", "verified"]);
const evidenceRule = listOf(
  shape({
    kind: [oneOf(["bus", "camera", "owner", "other"]), "required"],
    detail: [text({ trim: true, min: 1, max: 1000 }), "required"],
  }),
  { max: 10 },
);

export const protocolCommandRule: Rule = shape({
  name: [text({ trim: true, min: 1, max: 120 }), "required"],
  meaning: [text({ max: 1000 }), "required"],
  direction: oneOf(["to_unit", "from_unit", "both"]),
  frame: text({ max: 1000 }),
  params: text({ max: 1000 }),
  status: [STATUS, "required"],
  evidence: evidenceRule,
});

export const protocolFieldRule: Rule = shape({
  byte: [text({ trim: true, min: 1, max: 20 }), "required"],
  bits: text({ max: 20 }),
  name: [text({ trim: true, min: 1, max: 120 }), "required"],
  values: [text({ max: 2000 }), "required"],
  unit: text({ max: 40 }),
  status: [STATUS, "required"],
  evidence: evidenceRule,
});

/** A card as its JSON file in a home keeps it (without the box, which the home names). */
export const protocolCardRule: Rule = shape({
  id: [text({ min: 1, max: 80 }), "required"],
  title: [text({ min: 1, max: 200 }), "required"],
  medium: text({ max: 40 }),
  brand: text({ max: 80 }),
  model: text({ max: 80 }),
  frequency: text({ max: 80 }),
  encoding: text({ max: 400 }),
  layout: text({ max: 4000 }),
  checksum: text({ max: 400 }),
  examples: [listOf(text({ max: 1000 }), { max: 50 }), "required"],
  commands: listOf(protocolCommandRule, { max: 200 }),
  fields: listOf(protocolFieldRule, { max: 200 }),
  confidence: [oneOf(["guess", "partial", "confirmed"]), "required"],
  notes: text({ max: 8000 }),
  updatedAt: [text({ min: 1 }), "required"],
});
