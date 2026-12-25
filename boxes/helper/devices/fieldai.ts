/**
 * What the helper knows about ESP32 field devices beyond the wire protocol: which STM32 board sits behind a
 * box (as the firmware's host tools decide it), the firmware targets each one accepts, how a healthy STM app
 * reports itself, and the commands a person can type, with what each does and whether it only reads.
 */

/**
 * The board behind a field box: an STM32 bus adapter app, the RF dev board or the arm/camera box. The kind
 * names are the firmware's own (its `board` values and manifest targets), so they stay as the firmware has them.
 */
export const BOARD_KINDS = ["lg", "mhi", "toshiba", "rf", "vmi", "arm"] as const;
export type BoardKind = (typeof BOARD_KINDS)[number];

/** What the STM bootloader accepts as an app: its size limit and the top of the chip's RAM (the first stack pointer). */
export interface StmAppLimits {
  appMax: number;
  ramEnd: number;
}

export interface BoardProfile {
  kind: BoardKind;
  title: string;
  /** The ESP firmware target its manifests name: the arm box and the ESP32-C3 run other images. */
  espTarget: "esp" | "esp-arm" | "esp-c3";
  /** The STM app's manifest target; none on the arm box (no STM32). */
  appTarget?: string;
  /** The STM bootloader's manifest target, on boards whose app can replace its bootloader. */
  bootTarget?: string;
  /** `STM STATUS` `device` of this board's app, and the flag it sets true while its outputs are safe. */
  stmDevice?: string;
  safeFlag?: string;
  /** Set on boards whose STM32 is larger than the STM32F030C8 the others carry. */
  stmLimits?: StmAppLimits;
}

export const BOARDS: Readonly<Record<BoardKind, BoardProfile>> = {
  lg: {
    kind: "lg",
    title: "Wired bus adapter",
    espTarget: "esp",
    appTarget: "stm-lg",
    stmDevice: "lg-wired-stm32",
    safeFlag: "pa9_output_low",
  },
  mhi: {
    kind: "mhi",
    title: "VRF bus adapter A",
    espTarget: "esp",
    appTarget: "stm-mhi",
    bootTarget: "stm-boot-mhi",
    stmDevice: "mhi-vrf-stm32",
    safeFlag: "din_idle_high",
  },
  toshiba: {
    kind: "toshiba",
    title: "VRF bus adapter B",
    espTarget: "esp",
    appTarget: "stm-toshiba",
    bootTarget: "stm-boot-toshiba",
    stmDevice: "toshiba-vrf-stm32",
    safeFlag: "din_idle_high",
  },
  rf: {
    kind: "rf",
    title: "RF (Si4463)",
    espTarget: "esp",
    appTarget: "stm-rf",
    stmDevice: "field-ai-stm32",
    safeFlag: "rf_tx_off",
  },
  vmi: {
    kind: "vmi",
    title: "VRF gateway (XYE)",
    espTarget: "esp-c3",
    appTarget: "stm-vmi",
    stmDevice: "midea-vrf-stm32",
    safeFlag: "init_ok",
    stmLimits: { appMax: 0x20000, ramEnd: 0x20008000 },
  },
  arm: { kind: "arm", title: "Arm and camera", espTarget: "esp-arm" },
};

/** Older devices.json entries without `board` name it by their label, as the firmware's host tools do. */
const LABEL_BOARD: Record<string, BoardKind> = {
  "field-ai-box": "lg",
  "mhi-vrf-gateway": "mhi",
  "field-arm": "arm",
};

export function isBoardKind(value: unknown): value is BoardKind {
  return typeof value === "string" && (BOARD_KINDS as readonly string[]).includes(value);
}

/** The board of a devices.json entry: its `board`, else what its `label` implies, else unknown. */
export function boardOf(entry: { board?: unknown; label?: unknown }): BoardKind | undefined {
  if (isBoardKind(entry.board)) return entry.board;
  return typeof entry.label === "string" ? LABEL_BOARD[entry.label] : undefined;
}

/** One command a person can type into a board's command box. */
export interface CatalogCommand {
  /** What to type, with placeholders in angle brackets: `GPIO WRITE <pin> <0|1>`. */
  syntax: string;
  summary: string;
  /** True when it only reads; everything else changes the board. */
  reads: boolean;
  /** The boards whose firmware has it; the bus and radio adapters when absent (ESP commands: all). */
  boards?: readonly BoardKind[];
}

const ADAPTERS: readonly BoardKind[] = ["lg", "mhi", "toshiba", "rf"];
const STM_BOARDS: readonly BoardKind[] = [...ADAPTERS, "vmi"];
const VRF: readonly BoardKind[] = ["mhi", "toshiba"];

/** The commands of the device firmware (its ESP command allow-list and the STM apps' parsers). */
export const COMMANDS: readonly CatalogCommand[] = [
  {
    syntax: "STATUS",
    summary: "ESP32: firmware, Wi-Fi, signal, cloud link, OTA slot",
    reads: true,
    boards: BOARD_KINDS,
  },
  { syntax: "PING <token>", summary: "ESP32 answers with the token", reads: true, boards: BOARD_KINDS },
  {
    syntax: "GPIO LIST",
    summary: "Every ESP32 pin: mode, pull, level, role",
    reads: true,
    boards: BOARD_KINDS,
  },
  { syntax: "GPIO READ <pin>", summary: "One ESP32 pin in detail", reads: true, boards: BOARD_KINDS },
  {
    syntax: "GPIO MODE <pin> <in|up|down|out|od> [0|1]",
    summary: "Set an ESP32 pin's mode (not kept over a reboot)",
    reads: false,
    boards: BOARD_KINDS,
  },
  {
    syntax: "GPIO WRITE <pin> <0|1>",
    summary: "Drive an ESP32 output pin",
    reads: false,
    boards: BOARD_KINDS,
  },
  {
    syntax: "STM STATUS",
    summary: "The STM32 app: version, bus and safety flags",
    reads: true,
    boards: STM_BOARDS,
  },
  { syntax: "STM PING <token>", summary: "Round trip through the STM32", reads: true, boards: STM_BOARDS },
  { syntax: "STM GPIO LIST", summary: "Every STM32 pin", reads: true, boards: VRF },
  { syntax: "STM GPIO PORT <A-F>", summary: "One STM32 port", reads: true, boards: VRF },
  { syntax: "STM GPIO READ <pin>", summary: "One STM32 pin, e.g. PA9", reads: true, boards: VRF },
  { syntax: "STM GPIO MODE <pin> <mode>", summary: "Set an STM32 pin's mode", reads: false, boards: VRF },
  { syntax: "STM GPIO WRITE <pin> <0|1>", summary: "Drive an STM32 pin", reads: false, boards: VRF },
  { syntax: "STM OLED <row> <text>", summary: "Write one OLED row (0-7)", reads: false, boards: ADAPTERS },
  { syntax: "STM OLED CLEAR", summary: "Clear the OLED", reads: false, boards: ADAPTERS },
  {
    syntax: "STM BUS STATUS",
    summary: "Bus: armed, sends, line config, queue; the gateway's units",
    reads: true,
    boards: STM_BOARDS,
  },
  { syntax: "STM BUS STATS", summary: "Bus receive counters and errors", reads: true, boards: VRF },
  { syntax: "STM BUS CFG", summary: "Bus line settings (baud, parity, framing)", reads: true, boards: VRF },
  { syntax: "STM BUS RXQ", summary: "Receive queue state", reads: true, boards: VRF },
  {
    syntax: "STM BUS READ <seq>",
    summary: "Received frames from a sequence number",
    reads: true,
    boards: [...VRF, "vmi"],
  },
  {
    syntax: "STM BUS PULL",
    summary: "Next received frames (moves the read cursor)",
    reads: false,
    boards: VRF,
  },
  { syntax: "STM BUS PINS", summary: "Bus pin levels", reads: true, boards: ["mhi"] },
  {
    syntax: "STM BUS PINS <ms>",
    summary: "Sample the bus pins for 10-10000 ms",
    reads: false,
    boards: ["mhi"],
  },
  { syntax: "STM BUS CFG <settings>", summary: "Change the bus line settings", reads: false, boards: VRF },
  { syntax: "STM BUS ARM <seconds>", summary: "Allow sending on the bus for 1-3600 s", reads: false },
  { syntax: "STM BUS DISARM", summary: "Stop allowing sends on the bus", reads: false },
  { syntax: "STM BUS SEND <hex>", summary: "Send one frame on the bus (needs ARM)", reads: false },
  { syntax: "STM BUS MASTER STATUS", summary: "Bus master scheduler state", reads: true, boards: ["mhi"] },
  {
    syntax: "STM BUS MASTER <ON|OFF|SET …|CLEAR …>",
    summary: "Run or change the bus master schedule",
    reads: false,
    boards: ["mhi"],
  },
  {
    syntax: "STM RF STATUS",
    summary: "Radio part, profile, frequency, TX count",
    reads: true,
    boards: STM_BOARDS,
  },
  { syntax: "STM RF RAW STATUS", summary: "Raw OOK capture state", reads: true },
  { syntax: "STM RF RAW READ <offset>", summary: "Edges of the last raw capture", reads: true },
  { syntax: "STM RF RX", summary: "Radio packet receive", reads: false, boards: ["rf"] },
  { syntax: "STM RF IDLE", summary: "Radio idle", reads: false },
  { syntax: "STM RF READ", summary: "Pop one received packet", reads: false, boards: ["rf"] },
  {
    syntax: "STM RF CONFIG <hz> <pa>",
    summary: "Frequency and PA code (no transmit)",
    reads: false,
    boards: ["rf"],
  },
  { syntax: "STM RF RAW START <args>", summary: "Start a raw OOK capture", reads: false },
  { syntax: "STM RF TXENABLE <0|1>", summary: "Allow or forbid radio transmit", reads: false },
  {
    syntax: "STM RF PREVIEW <hex>",
    summary: "Preview one packet (no transmit)",
    reads: false,
    boards: ["rf"],
  },
  { syntax: "STM RF TX <hex>", summary: "Transmit one packet", reads: false, boards: ["rf"] },
  {
    syntax: "STM BLU INFO",
    summary: "STM bootloader: CRC, size, write protection",
    reads: true,
    boards: VRF,
  },
  { syntax: "STM BLU R <offset> <n>", summary: "Read bootloader bytes", reads: true, boards: VRF },
];

/** The commands a board's firmware has. */
export function commandsFor(board: BoardKind | undefined): CatalogCommand[] {
  return COMMANDS.filter((command) => {
    if (board === undefined) return true;
    if (board === "arm") return command.boards?.includes("arm") === true;
    return (command.boards ?? ADAPTERS).includes(board);
  });
}

/** Arm requests (`{"type":"arm","op":…}`) that only read. */
export const ARM_READ_OPS: readonly string[] = ["status", "poses"];
export const ARM_OPS = [
  "status",
  "poses",
  "stop",
  "move",
  "seq",
  "scan",
  "cfg",
  "limits",
  "torque",
  "pose_save",
  "pose_del",
] as const;
export type ArmOp = (typeof ARM_OPS)[number];

/**
 * Wi-Fi requests (`{"type":"wifi","op":…}`): `use`, `add` and `forget` change the board, `ap` reveals the
 * password of the box's own network and `ap_open` (ESP 0.8.0) also opens that network for 10 minutes.
 */
export const WIFI_OPS = ["list", "scan", "use", "add", "forget", "ap", "ap_open"] as const;
export type WifiOp = (typeof WIFI_OPS)[number];
export const WIFI_READ_OPS: readonly string[] = ["list", "scan"];

/**
 * Key labeling (ESP 0.8.0, `{"type":"label","op":…}`): someone picks the remote key they are about to press,
 * presses it, then picks what the air conditioner's screen shows; the box keeps the bus frames around the
 * press. `state` and `log` only read; `press`, `value` and `cancel` drive the run (nothing goes on the bus).
 */
export const LABEL_OPS = ["state", "press", "value", "cancel", "log"] as const;
export type LabelOp = (typeof LABEL_OPS)[number];
/** The screen value meaning "nothing changed on the screen". */
export const LABEL_NONE = "none";
const ON_OFF = ["on", "off"] as const;
const TEMPS = Array.from({ length: 15 }, (_, i) => String(16 + i));
/**
 * The keys of an air conditioner's remote, any brand, with the screen values each may lead to. The same ids
 * are on the box's own page (esp32/src/local_web.h in field-ai-box): change both together.
 */
export const LABEL_KEYS: readonly { key: string; values: readonly string[] }[] = [
  { key: "power", values: ON_OFF },
  { key: "temp_up", values: TEMPS },
  { key: "temp_down", values: TEMPS },
  { key: "mode", values: ["cool", "heat", "fan", "dry", "auto"] },
  { key: "fan", values: ["low", "mid", "high", "auto"] },
  { key: "swing", values: ["moving", "fixed"] },
  { key: "turbo", values: ON_OFF },
  { key: "sleep", values: ON_OFF },
  { key: "timer", values: ON_OFF },
  { key: "other", values: ["pressed"] },
];

/** Camera resolutions the firmware takes. */
export const CAMERA_RESOLUTIONS = ["QVGA", "VGA", "SVGA", "XGA", "HD", "SXGA", "UXGA"] as const;

/** The ESP's STM watch (ESP 0.7.0+): status only reads; the rest change the box. */
export const STM_WATCH_OPS = ["status", "watch", "auto", "board", "restore"] as const;
export type StmWatchOp = (typeof STM_WATCH_OPS)[number];

export interface FaultInfo {
  name: string;
  /** What it means, in a line. */
  title: string;
  /** Where to look first. */
  hint: string;
  /** How bad it is when it holds. */
  severity: "critical" | "warning" | "info";
  /** It is about the STM32 or the board setup (the box_fault health rule covers these). */
  stm: boolean;
}

/**
 * The box's own fault codes, as the device firmware defines them. A code never changes
 * meaning; a new problem gets a new number.
 */
export const FAULTS: Readonly<Record<string, FaultInfo>> = {
  F01: {
    name: "stm_silent",
    title: "The STM32 does not answer",
    hint: "Its supply (does it come from the air conditioner?) and the ESP IO4/IO5 to STM UART wires. The ESP tries one NRST pulse every 30 min.",
    severity: "critical",
    stm: true,
  },
  F02: {
    name: "stm_in_bootloader",
    title: "The STM32 waits in its bootloader with no bootable app",
    hint: "The last update probably failed. The ESP puts its last good app back by itself (see F03/F04).",
    severity: "critical",
    stm: true,
  },
  F03: {
    name: "stm_recovery_failed",
    title: "The ESP could not put the last good STM app back",
    hint: "The detail names the step: enter → the NRST wire, write/commit → the UART, health → the app itself.",
    severity: "critical",
    stm: true,
  },
  F04: {
    name: "stm_no_good_image",
    title: "No last good STM app stored on the ESP",
    hint: "Install an STM app with a firmware update: every confirmed update is kept on the ESP as its good copy.",
    severity: "warning",
    stm: true,
  },
  F05: {
    name: "stm_watchdog",
    title: "The STM app hung and its watchdog restarted it",
    hint: "If it repeats, a firmware bug: look at what was sent just before.",
    severity: "warning",
    stm: true,
  },
  F06: {
    name: "stm_line_errors",
    title: "Corrupted lines between the ESP and the STM32",
    hint: "Cable length, noise, a shared ground.",
    severity: "warning",
    stm: true,
  },
  F07: {
    name: "board_unknown",
    title: "The ESP does not know its STM board",
    hint: "STM updates are refused until it is set; the helper sets it from the box's board kind.",
    severity: "warning",
    stm: true,
  },
  F08: {
    name: "board_mismatch",
    title: "The STM app is for another board than the one set",
    hint: "A wrong board setting or a wrong image. STM updates are refused meanwhile.",
    severity: "critical",
    stm: true,
  },
  F09: {
    name: "esp_rolled_back",
    title: "A new ESP image failed and the previous one runs again",
    hint: "The detail says which version went back.",
    severity: "warning",
    stm: false,
  },
  F10: {
    name: "esp_crash",
    title: "The ESP restarted after a crash",
    hint: "The detail gives the reason; brownout means the supply dipped.",
    severity: "warning",
    stm: false,
  },
  F11: {
    name: "wifi_weak",
    title: "Weak Wi-Fi for 5 minutes",
    hint: "Antenna direction, where the box sits, a closer access point.",
    severity: "info",
    stm: false,
  },
};

/** A fault's title, also for a code this helper does not know yet. */
export const faultTitle = (code: string, name?: string): string =>
  FAULTS[code]?.title ?? (name ? name.replace(/_/g, " ") : code);
