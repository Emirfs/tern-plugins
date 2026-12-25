/**
 * Firmware updates over the device link, step for step like the firmware's host tools, so a board sees
 * the same conversation whichever host drives it:
 *
 * - `pushEspFirmware`: `ota_begin` with the signed manifest (the board checks the
 *   signature before writing anything), `ota_data` chunks six at a time (the board writes them in order and
 *   reports where it is), `ota_end` (SHA-256, boot switch, reboot), then the `online` event and `ota_status`
 *   until the new version runs confirmed. The board rolls back by itself if the new image never reaches
 *   the cloud within five minutes.
 * - `pushStmApp`: the ESP bridges bootloader lines (`stm_bl`): enter, unlock with
 *   the signed manifest, `BL SYNC`/`ERASE`/`W`/`COMMIT` in batches, `BL BOOT`, a health check through
 *   `STM STATUS` (device, version, its safety flag), `BL CONFIRM`, health again. If that fails and a last
 *   good image is known, it is put back the same way.
 * - `updateStmBootloader`: a CRC-checked backup read first, then the new
 *   bootloader staged, checked, flashed by the STM app itself (`STM BLU …` behind the ESP's signed gate),
 *   read back, write protection restored, and a boot test; a failure writes the backup back.
 */

import type { BoardProfile } from "./fieldai.ts";
import {
  checkStmAppImage,
  checkStmBootImage,
  crcHex,
  type FirmwareManifest,
  parseBootInfo,
  STM_BOOT_SIZE,
  sha256Hex,
} from "./firmware.ts";
import type { DeviceChannel, DeviceMessage } from "./link.ts";

export interface UpdateProgress {
  /** begin, upload, reboot, confirm, enter, flash, health, backup, check, readback, protect, boot_test, restore */
  stage: string;
  done?: number;
  total?: number;
  note?: string;
}

export interface UpdateTiming {
  /** Between polls of the board's state. */
  pollMs: number;
  rebootTimeoutMs: number;
  confirmTimeoutMs: number;
  healthTimeoutMs: number;
  /** How long an app that does not answer is given to fall into its bootloader. */
  enterPatienceMs: number;
  wrpTimeoutMs: number;
}

export const UPDATE_TIMING: UpdateTiming = {
  pollMs: 2_000,
  rebootTimeoutMs: 180_000,
  confirmTimeoutMs: 240_000,
  healthTimeoutMs: 25_000,
  enterPatienceMs: 60_000,
  wrpTimeoutMs: 45_000,
};

export interface UpdateOptions {
  progress?(progress: UpdateProgress): void;
  signal?: AbortSignal;
  timing?: Partial<UpdateTiming>;
}

export class UpdateError extends Error {
  constructor(
    readonly stage: string,
    message: string,
    readonly detail?: Record<string, unknown>,
  ) {
    super(message);
  }
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

class Flow {
  readonly timing: UpdateTiming;
  constructor(
    readonly channel: DeviceChannel,
    readonly options: UpdateOptions,
  ) {
    this.timing = { ...UPDATE_TIMING, ...options.timing };
  }

  step(progress: UpdateProgress): void {
    if (this.options.signal?.aborted) throw new UpdateError(progress.stage, "Cancelled.");
    this.options.progress?.(progress);
  }

  checkCancel(stage: string): void {
    if (this.options.signal?.aborted) throw new UpdateError(stage, "Cancelled.");
  }

  /** A request retried on timeouts (each send carries a new `seq`, so the board takes the retry). */
  async ask(stage: string, message: DeviceMessage, timeoutMs: number, tries = 4) {
    let last: unknown;
    for (let attempt = 0; attempt < tries; attempt++) {
      this.checkCancel(stage);
      try {
        return await this.channel.request(message, { timeoutMs });
      } catch (error) {
        last = error;
      }
    }
    throw new UpdateError(
      stage,
      `No reply to ${String(message.op ?? message.cmd ?? message.type)}: ${last instanceof Error ? last.message : String(last)}`,
    );
  }

  cmd(stage: string, line: string, timeoutMs = 12_000, tries = 3) {
    return this.ask(stage, { type: "cmd", cmd: line }, timeoutMs, tries);
  }
}

// ESP32 over-the-air update.

export interface EspUpdateResult {
  ok: true;
  version: string;
  uploadMs: number;
  totalMs: number;
  status: Record<string, unknown>;
}

const ESP_CHUNK = 2048;
const ESP_WINDOW = 6;

export async function pushEspFirmware(
  channel: DeviceChannel,
  image: Uint8Array,
  manifest: FirmwareManifest,
  options: UpdateOptions = {},
): Promise<EspUpdateResult> {
  const flow = new Flow(channel, options);
  const started = Date.now();
  if (manifest.size !== image.length || manifest.sha256 !== sha256Hex(image))
    throw new UpdateError("begin", "The manifest does not describe this image.");
  flow.step({ stage: "begin", note: `${manifest.target} ${manifest.version}` });
  const begin = await flow.ask("begin", { type: "ota_begin", ...manifest }, 20_000);
  if (begin.ok !== true)
    throw new UpdateError(
      "begin",
      `The board refused the update: ${String(begin.error ?? "no reason")}.`,
      begin,
    );
  try {
    let offset = 0;
    let stalls = 0;
    while (offset < image.length) {
      flow.step({ stage: "upload", done: offset, total: image.length });
      const offsets: number[] = [];
      for (let at = offset; at < Math.min(image.length, offset + ESP_WINDOW * ESP_CHUNK); at += ESP_CHUNK)
        offsets.push(at);
      // The board applies chunks in arrival order and answers each with its real write offset: a gap is
      // `out_of_order` and the next window simply starts where it is.
      const replies = await Promise.all(
        offsets.map((at) =>
          channel
            .request(
              {
                type: "ota_data",
                off: at,
                d: Buffer.from(image.subarray(at, at + ESP_CHUNK)).toString("base64"),
              },
              { timeoutMs: 15_000 },
            )
            .catch((): Record<string, unknown> => ({ ok: false, error: "timeout" })),
        ),
      );
      const hard = replies.find(
        (reply) => reply.ok !== true && reply.error !== "out_of_order" && reply.error !== "timeout",
      );
      if (hard) throw new UpdateError("upload", `Upload failed at ${offset}: ${String(hard.error)}.`, hard);
      const written = replies.map((reply) => reply.written).filter((value) => typeof value === "number");
      let next = written.length > 0 ? Math.max(...written) : offset;
      if (next <= offset) {
        stalls++;
        if (stalls > 5) throw new UpdateError("upload", `No progress at ${offset}.`);
        const state = await flow.ask("upload", { type: "ota_status" }, 10_000);
        if (state.active !== true)
          throw new UpdateError("upload", "The board lost the update session.", state);
        next = typeof state.written === "number" ? state.written : offset;
      } else stalls = 0;
      offset = next;
    }
    flow.step({ stage: "upload", done: image.length, total: image.length });
    // Listen for the reboot before asking for it: the online event may come quickly.
    const online = channel.nextEvent((body) => body.event === "online", flow.timing.rebootTimeoutMs);
    online.catch(() => {});
    const end = await flow.ask("end", { type: "ota_end" }, 20_000);
    if (end.ok !== true)
      throw new UpdateError("end", `The board refused the image: ${String(end.error)}.`, end);
    const uploadMs = Date.now() - started;
    flow.step({ stage: "reboot" });
    let event: Record<string, unknown>;
    try {
      event = await online;
    } catch {
      throw new UpdateError("reboot", "The board did not come back online after the update.");
    }
    if (typeof event.rolled_back === "string" && event.rolled_back !== "")
      throw new UpdateError("reboot", `The board rolled back: ${event.rolled_back}.`, event);
    // Any authenticated message confirms the new image on the board; ota_status also says it did.
    const deadline = Date.now() + flow.timing.confirmTimeoutMs;
    let state: Record<string, unknown> = {};
    while (Date.now() < deadline) {
      flow.step({ stage: "confirm" });
      state = await flow.ask("confirm", { type: "ota_status" }, 10_000);
      if (state.fw === manifest.version && state.pending_verify !== true)
        return {
          ok: true,
          version: manifest.version,
          uploadMs,
          totalMs: Date.now() - started,
          status: state,
        };
      await sleep(flow.timing.pollMs);
    }
    throw new UpdateError(
      "confirm",
      `The board runs ${String(state.fw)}, not ${manifest.version}, confirmed.`,
      state,
    );
  } catch (error) {
    if (error instanceof UpdateError && (error.stage === "upload" || error.message === "Cancelled."))
      await channel.request({ type: "ota_abort" }, { timeoutMs: 5_000 }).catch(() => {});
    throw error;
  }
}

// STM32 app through the ESP's bootloader bridge.

/** A UART glitch between ESP and STM: the line never took effect, so it is sent again. */
const TRANSIENT = new Set(["BL ERR line", "BL ERR esp_timeout"]);
const STM_CHUNK = 128;
const STM_BATCH = 8;

async function blLines(flow: Flow, stage: string, lines: string[], retries = 3): Promise<string[]> {
  const done: string[] = [];
  for (let attempt = 0; attempt <= retries; attempt++) {
    const todo = lines.slice(done.length);
    const reply = await flow.ask(stage, { type: "stm_bl", op: "lines", lines: todo }, 20_000);
    const replies = Array.isArray(reply.replies) ? reply.replies.map(String) : [];
    const ok = replies.filter((line) => line.startsWith("BL OK"));
    done.push(...ok);
    if (reply.ok === true && done.length === lines.length) return done;
    const bad = replies[ok.length] ?? String(reply.error ?? "no reply");
    if (!TRANSIENT.has(bad) || attempt === retries)
      throw new UpdateError(stage, `${(todo[ok.length] ?? "").slice(0, 24)} -> ${bad}`);
  }
  throw new UpdateError(stage, "Bootloader lines did not go through.");
}

async function enterBootloader(flow: Flow, patienceMs: number) {
  const until = Date.now() + patienceMs;
  for (;;) {
    flow.checkCancel("enter");
    const reply = await flow.ask("enter", { type: "stm_bl", op: "enter" }, 20_000);
    if (reply.ok === true) return reply;
    if (Date.now() >= until)
      throw new UpdateError(
        "enter",
        "The STM bootloader is not reachable (wire ESP IO6 to the STM's NRST to recover a hung app).",
        reply,
      );
    await sleep(3_000);
  }
}

/** Polls `STM STATUS` until the board's app reports itself, the version and its safety flag. */
async function stmHealth(flow: Flow, board: BoardProfile, version: string | undefined, waitMs: number) {
  const until = Date.now() + waitMs;
  let last: Record<string, unknown> | undefined;
  while (Date.now() < until) {
    flow.checkCancel("health");
    try {
      last = await flow.channel.request({ type: "cmd", cmd: "STM STATUS" }, { timeoutMs: 6_000 });
      if (
        last.device === board.stmDevice &&
        (version === undefined || last.version === version) &&
        (board.safeFlag === undefined || last[board.safeFlag] === true)
      )
        return last;
    } catch {
      // Rebooting: ask again.
    }
    await sleep(Math.min(1_500, flow.timing.pollMs));
  }
  throw new UpdateError("health", `The app ${version ?? ""} is not healthy.`, last ? { last } : undefined);
}

export interface StmUpdateResult {
  ok: true;
  version: string;
  confirmed: true;
  status: Record<string, unknown>;
}

export interface StmImage {
  image: Uint8Array;
  manifest: FirmwareManifest;
}

async function installStmApp(flow: Flow, board: BoardProfile, release: StmImage, patienceMs: number) {
  const image = checkStmAppImage(release.image, board.stmLimits);
  if (release.manifest.size !== image.length)
    throw new UpdateError("unlock", "The manifest must describe the even-padded image.");
  flow.step({ stage: "enter" });
  await enterBootloader(flow, patienceMs);
  const unlock = await flow.ask("unlock", { type: "stm_bl", op: "unlock", ...release.manifest }, 20_000);
  if (unlock.ok !== true)
    throw new UpdateError("unlock", `The ESP refused the manifest: ${String(unlock.error)}.`, unlock);
  const lines = ["BL SYNC", "BL ERASE"];
  for (let at = 0; at < image.length; at += STM_CHUNK)
    lines.push(`BL W ${at.toString(16)} ${Buffer.from(image.subarray(at, at + STM_CHUNK)).toString("hex")}`);
  lines.push(`BL COMMIT ${image.length} ${crcHex(image)}`);
  let replies: string[] = [];
  for (let at = 0; at < lines.length; at += STM_BATCH) {
    flow.step({ stage: "flash", done: at, total: lines.length });
    replies = await blLines(flow, "flash", lines.slice(at, at + STM_BATCH));
  }
  const info = parseBootInfo(replies.at(-1) ?? "");
  if (info.state !== "pending")
    throw new UpdateError("flash", `Commit left the app ${String(info.state)}.`, info);
  await blLines(flow, "flash", ["BL BOOT"]);
}

async function pushStmOnce(flow: Flow, board: BoardProfile, release: StmImage, patienceMs: number) {
  const version = release.manifest.version;
  await installStmApp(flow, board, release, patienceMs);
  flow.step({ stage: "health", note: version });
  await stmHealth(flow, board, version, flow.timing.healthTimeoutMs);
  flow.step({ stage: "confirm" });
  const entered = await flow.ask("confirm", { type: "stm_bl", op: "enter" }, 20_000);
  if (entered.ok !== true)
    throw new UpdateError("confirm", "Cannot re-enter the bootloader to confirm.", entered);
  const replies = await blLines(flow, "confirm", ["BL CONFIRM", "BL BOOT"]);
  const info = parseBootInfo(replies[0] ?? "");
  if (info.state !== "confirmed")
    throw new UpdateError("confirm", `Confirm left ${String(info.state)}.`, info);
  const status = await stmHealth(flow, board, version, flow.timing.healthTimeoutMs);
  return { ok: true as const, version, confirmed: true as const, status };
}

/**
 * Installs and confirms an STM app. `good` is put back if the new one fails; the error then says whether
 * that worked (`detail.restored`).
 */
export async function pushStmApp(
  channel: DeviceChannel,
  board: BoardProfile,
  release: StmImage,
  options: UpdateOptions & { good?: StmImage } = {},
): Promise<StmUpdateResult> {
  if (!board.appTarget || !board.stmDevice)
    throw new UpdateError("begin", `A ${board.title} box has no STM app.`);
  if (release.manifest.target !== board.appTarget)
    throw new UpdateError(
      "begin",
      `This image is for ${release.manifest.target}, the board takes ${board.appTarget}.`,
    );
  const flow = new Flow(channel, options);
  try {
    return await pushStmOnce(flow, board, release, 0);
  } catch (error) {
    if (!(error instanceof UpdateError) || error.message === "Cancelled.") throw error;
    if (!options.good) {
      await channel.request({ type: "stm_bl", op: "exit" }, { timeoutMs: 5_000 }).catch(() => {});
      throw error;
    }
    flow.step({ stage: "restore", note: options.good.manifest.version });
    try {
      const back = await pushStmOnce(flow, board, options.good, flow.timing.enterPatienceMs);
      throw new UpdateError(error.stage, error.message, { restored: back.version });
    } catch (restoreError) {
      if (restoreError instanceof UpdateError && restoreError.detail?.restored) throw restoreError;
      throw new UpdateError(error.stage, error.message, {
        restoreFailed: restoreError instanceof Error ? restoreError.message : String(restoreError),
      });
    }
  }
}

// STM32 bootloader, replaced by the running app.

export interface BootUpdateResult {
  ok: true;
  changed: boolean;
  before: Record<string, unknown>;
  after: Record<string, unknown>;
}

export interface BootUpdateOptions extends UpdateOptions {
  /** Signs an image for this board's boot target: the new one, and the backup if it must go back. */
  sign(target: string, version: string, image: Uint8Array): FirmwareManifest;
  /** Gets the 8 KB backup read before anything changes, to keep it. */
  backup(data: Uint8Array, info: Record<string, unknown>): void;
}

const BLU_WRITE = 64;
const BLU_READ = 128;

async function bluInfo(flow: Flow, stage: string) {
  const info = await flow.cmd(stage, "STM BLU INFO");
  if (info.error === "unsupported_command")
    throw new UpdateError(stage, "This STM app cannot update its bootloader (a newer STM app is needed).");
  if (info.error === "not_allowed") throw new UpdateError(stage, "The ESP firmware is older than 0.6.5.");
  if (info.ok !== true) throw new UpdateError(stage, `STM BLU INFO -> ${JSON.stringify(info)}`, info);
  return info;
}

async function bluOk(flow: Flow, stage: string, line: string, timeoutMs = 12_000) {
  const reply = await flow.cmd(stage, line, timeoutMs);
  if (reply.ok !== true)
    throw new UpdateError(stage, `${line.slice(0, 40)} -> ${JSON.stringify(reply)}`, reply);
  return reply;
}

async function readBoot(flow: Flow, stage: string): Promise<Uint8Array> {
  const out = new Uint8Array(STM_BOOT_SIZE);
  for (let at = 0; at < STM_BOOT_SIZE; at += BLU_READ) {
    flow.step({ stage, done: at, total: STM_BOOT_SIZE });
    const reply = await bluOk(flow, stage, `STM BLU R ${at} ${BLU_READ}`);
    if (reply.off !== at) throw new UpdateError(stage, `Readback offset ${String(reply.off)} is not ${at}.`);
    out.set(Buffer.from(String(reply.hex ?? ""), "hex").subarray(0, BLU_READ), at);
  }
  return out;
}

async function waitWrp(flow: Flow, want: boolean) {
  const until = Date.now() + flow.timing.wrpTimeoutMs;
  let last: Record<string, unknown> | undefined;
  await sleep(Math.min(2_000, flow.timing.pollMs));
  while (Date.now() < until) {
    try {
      last = await flow.channel.request({ type: "cmd", cmd: "STM BLU INFO" }, { timeoutMs: 6_000 });
      if (last.ok === true && last.boot_wrp === want) return last;
    } catch {
      // The STM restarts after an option-byte change.
    }
    await sleep(Math.min(1_500, flow.timing.pollMs));
  }
  throw new UpdateError("protect", `The app did not come back with write protection ${want ? "on" : "off"}.`);
}

async function writeBoot(flow: Flow, image: Uint8Array, manifest: FirmwareManifest): Promise<Uint8Array> {
  const unlock = await flow.ask("unlock", { type: "stm_blu", op: "unlock", ...manifest }, 15_000);
  if (unlock.ok !== true)
    throw new UpdateError("unlock", `The ESP gate refused the manifest: ${String(unlock.error)}.`);
  const crc = crcHex(image);
  await bluOk(flow, "stage", "STM BLU ERASE");
  for (let at = 0; at < image.length; at += BLU_WRITE) {
    flow.step({ stage: "stage", done: at, total: image.length });
    await bluOk(
      flow,
      "stage",
      `STM BLU W ${at} ${Buffer.from(image.subarray(at, at + BLU_WRITE)).toString("hex")}`,
    );
  }
  await bluOk(flow, "check", `STM BLU CHECK ${image.length} ${crc}`);
  const state = await bluInfo(flow, "check");
  if (state.boot_wrp === true) {
    flow.step({ stage: "protect", note: "removing write protection" });
    await bluOk(flow, "protect", "STM BLU UNPROTECT");
    await waitWrp(flow, false);
    // The check state is in RAM: arm it again after the reset.
    await bluOk(flow, "check", `STM BLU CHECK ${image.length} ${crc}`);
  }
  flow.step({ stage: "flash" });
  const flash = await flow.cmd("flash", `STM BLU FLASH ${image.length} ${crc}`, 20_000);
  if (flash.ok !== true) throw new UpdateError("flash", `FLASH -> ${JSON.stringify(flash)}`, flash);
  return readBoot(flow, "readback");
}

const equal = (a: Uint8Array, b: Uint8Array) => a.length === b.length && a.every((byte, i) => byte === b[i]);

/** The image without the erased tail, even length. */
function trimmed(region: Uint8Array): Uint8Array {
  let end = region.length;
  while (end > 0 && region[end - 1] === 0xff) end--;
  return region.subarray(0, end + (end % 2));
}

export async function updateStmBootloader(
  channel: DeviceChannel,
  board: BoardProfile,
  newImage: Uint8Array,
  options: BootUpdateOptions,
): Promise<BootUpdateResult> {
  if (!board.bootTarget || !board.stmDevice)
    throw new UpdateError("begin", `A ${board.title} box cannot update its STM bootloader remotely.`);
  const flow = new Flow(channel, options);
  const image = checkStmBootImage(newImage);
  const status = await flow.cmd("begin", "STM STATUS");
  const appVersion = typeof status.version === "string" ? status.version : undefined;
  flow.step({ stage: "backup" });
  const before = await bluInfo(flow, "backup");
  const old = await readBoot(flow, "backup");
  if (crcHex(old) !== before.boot_crc)
    throw new UpdateError(
      "backup",
      `Backup CRC ${crcHex(old)} is not the board's ${String(before.boot_crc)}.`,
    );
  options.backup(old, before);
  const want = new Uint8Array(STM_BOOT_SIZE).fill(0xff);
  want.set(image);
  if (equal(old, want)) return { ok: true, changed: false, before, after: before };
  const sha = sha256Hex(image);
  let failure: UpdateError;
  try {
    const back = await writeBoot(
      flow,
      image,
      options.sign(board.bootTarget, `boot-${sha.slice(0, 8)}`, image),
    );
    if (!equal(back, want))
      throw new UpdateError("readback", "The bootloader read back differs from the image.");
    if (before.boot_wrp === true) {
      flow.step({ stage: "protect", note: "restoring write protection" });
      await bluOk(flow, "protect", "STM BLU PROTECT");
      await waitWrp(flow, true);
    }
    flow.step({ stage: "boot_test" });
    await enterBootloader(flow, 0);
    await blLines(flow, "boot_test", ["BL INFO", "BL BOOT"]);
    await stmHealth(flow, board, appVersion, 30_000);
    return { ok: true, changed: true, before, after: await bluInfo(flow, "after") };
  } catch (error) {
    if (!(error instanceof UpdateError) || error.message === "Cancelled.") throw error;
    failure = error;
  }
  // Something failed after the backup: put it back while the app still answers.
  flow.options.progress?.({ stage: "restore", note: failure.message });
  try {
    await bluInfo(flow, "restore");
  } catch (error) {
    throw new UpdateError(failure.stage, failure.message, {
      manualSwdRequired: true,
      restoreError: `The app does not answer: ${error instanceof Error ? error.message : String(error)}`,
    });
  }
  const restore = trimmed(old);
  try {
    const back = await writeBoot(
      flow,
      restore,
      options.sign(board.bootTarget, `restore-${Date.now() % 1_000_000}`, restore),
    );
    const ok = equal(back, old);
    if (ok && before.boot_wrp === true && (await bluInfo(flow, "restore")).boot_wrp !== true) {
      await bluOk(flow, "protect", "STM BLU PROTECT");
      await waitWrp(flow, true);
    }
    throw new UpdateError(
      failure.stage,
      failure.message,
      ok ? { restored: true } : { manualSwdRequired: true },
    );
  } catch (error) {
    if (error instanceof UpdateError && error.stage === failure.stage && error.message === failure.message)
      throw error;
    throw new UpdateError(failure.stage, failure.message, {
      manualSwdRequired: true,
      restoreError: error instanceof Error ? error.message : String(error),
    });
  }
}
