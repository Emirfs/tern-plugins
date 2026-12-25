/**
 * An in-memory field box for tests that follows the device firmware: `cmd` lines, the OLED, Wi-Fi, the
 * signed ESP OTA with its reboot and confirmation, the STM bootloader bridge (`stm_bl`) and the bootloader
 * gate (`STM BLU`), the camera's chunk stream and the arm. Use it as a `DeviceChannel` directly, or as
 * `FakeDevice`'s `handle` to put it behind the MQTT fake.
 */
import { BOARDS, type BoardKind, type BoardProfile } from "./fieldai.ts";
import { crcHex, type FirmwareManifest, STM_BOOT_SIZE, sha256Hex, verifyManifest } from "./firmware.ts";
import type { DeviceChannel, DeviceMessage, RequestOptions } from "./link.ts";

type Body = Record<string, unknown>;

/** What a `FakeFieldBox` starts as, and how it misbehaves on purpose. */
export interface FakeFieldBoxOptions {
  board: BoardKind;
  id?: string;
  espVersion?: string;
  stmVersion?: string;
  /** The firmware signing key's public half; manifests are checked against it like the firmware does. */
  publicKeyPem?: string;
  /** Milliseconds from `ota_end` to the `online` event of the new image. */
  rebootMs?: number;
  /** The new ESP image never reaches the cloud: the board comes back on the old one with `rolled_back`. */
  espRollsBack?: boolean;
  /** STM app versions that boot but report themselves unsafe (a broken release). */
  unhealthyStm?: string[];
  /** Camera chunks lost the first time they are sent. */
  dropChunks?: number[];
  bootWrp?: boolean;
  /** The bootloader the STM holds; a plausible 4 KB one by default. */
  bootImage?: Uint8Array;
}

/** A plausible STM image of `size` bytes linked at `base`: SP in RAM, reset vector inside. */
export function fakeStmImage(size: number, base: number, fill = 0x5a): Uint8Array {
  const image = new Uint8Array(size).fill(fill);
  const view = new DataView(image.buffer);
  view.setUint32(0, 0x20001000, true);
  view.setUint32(4, (base + 0x101) >>> 0, true);
  return image;
}

const hex8 = (n: number) => n.toString(16).padStart(8, "0");
const CAM_CHUNK = 1024;

export class FakeFieldBox implements DeviceChannel {
  readonly profile: BoardProfile;
  readonly received: Body[] = [];
  readonly events: Body[] = [];
  espVersion: string;
  stmVersion: string;
  pendingVerify = false;
  readonly oled: string[] = Array(8).fill("");
  readonly wifi = { saved: ["site-wifi"], current: "site-wifi", preferred: "" };
  bootRegion: Uint8Array;
  bootWrp: boolean;
  /** The camera's frame; its bytes are streamed in 1 KB chunks. */
  frame: Buffer = Buffer.from(Array.from({ length: 5000 }, (_, i) => (i * 7) & 0xff));
  readonly arm = {
    deg: [0, 10, 20, 30] as number[],
    torque: true,
    poses: { home: [0, 0, 0, 0] } as Record<string, number[]>,
  };
  readonly #options: FakeFieldBoxOptions;
  #ota: { manifest: Body; written: number; parts: Buffer[] } | undefined;
  #bl = { active: false, unlocked: undefined as Body | undefined, parts: [] as Buffer[], next: 0 };
  #stm: { state: string; seq: number; committed?: string } = { state: "confirmed", seq: 1 };
  #blu = { unlocked: undefined as Body | undefined, staged: [] as Buffer[], checked: false };
  /** ESP 0.7.0+'s STM watch: the STM board the ESP knows (null until it is told or learns it). */
  stmBoard: string | null = null;
  #frame: { id: string; parts: Buffer[] } | undefined;
  readonly #dropped = new Set<number>();
  #streams: ((body: Body) => void)[] = [];
  #waiters: { match: (body: Body) => boolean; resolve: (body: Body) => void }[] = [];
  #nextId = 0;

  constructor(options: FakeFieldBoxOptions) {
    this.#options = options;
    this.profile = BOARDS[options.board];
    this.espVersion = options.espVersion ?? "0.6.5";
    this.stmVersion = options.stmVersion ?? "0.2.9";
    this.bootWrp = options.bootWrp ?? false;
    const region = new Uint8Array(STM_BOOT_SIZE).fill(0xff);
    region.set(options.bootImage ?? fakeStmImage(4096, 0x08000000, 0x11));
    this.bootRegion = region;
  }

  // As a DeviceChannel.

  async request(message: DeviceMessage, options: RequestOptions = {}): Promise<Body> {
    const id = `r${++this.#nextId}`;
    const later: Body[] = [];
    if (options.chunk) {
      const chunk = options.chunk;
      this.#streams.push((body) => {
        if (body.id === id) chunk(body);
      });
    }
    const data = this.handle({ ...message, id }, (body) => later.push(body));
    // The reply first; chunks and events follow, like the board's loop.
    setTimeout(() => {
      for (const body of later) this.#deliver(body);
    }, 0);
    await Promise.resolve();
    return data;
  }

  nextEvent(match: (body: Body) => boolean, timeoutMs: number): Promise<Body> {
    const { promise, resolve, reject } = Promise.withResolvers<Body>();
    const waiter = { match, resolve };
    this.#waiters.push(waiter);
    setTimeout(() => {
      this.#waiters = this.#waiters.filter((other) => other !== waiter);
      reject(new Error("no such event"));
    }, timeoutMs);
    return promise;
  }

  release(): void {
    this.#streams = [];
  }

  #deliver(body: Body): void {
    if (body.type === "chunk") {
      for (const stream of this.#streams) stream(body);
      return;
    }
    this.events.push(body);
    for (const waiter of [...this.#waiters])
      if (waiter.match(body)) {
        this.#waiters = this.#waiters.filter((other) => other !== waiter);
        waiter.resolve(body);
      }
  }

  // The firmware.

  /** One authenticated request, as `dispatch()` answers it; `emit` sends chunks and events on `up`. */
  handle(message: Body, emit: (body: Body) => void): Body {
    this.received.push(message);
    // Any authenticated message confirms a pending image (`ota_note_cloud_ok`).
    this.pendingVerify = false;
    switch (message.type) {
      case "cmd":
        return this.#cmd(String(message.cmd ?? ""));
      case "display": {
        let row = Number(message.start ?? 2);
        if (message.clear === true) for (let r = row; r < 8; r++) this.oled[r] = "";
        for (const line of (message.lines as unknown[]) ?? []) if (row < 8) this.oled[row++] = String(line);
        return { ok: true };
      }
      case "wifi":
        return this.#wifi(message);
      case "ota_begin":
        return this.#otaBegin(message);
      case "ota_data":
        return this.#otaData(message);
      case "ota_end":
        return this.#otaEnd(emit);
      case "ota_abort":
        this.#ota = undefined;
        return { ok: true };
      case "ota_status":
        return {
          ok: true,
          fw: this.espVersion,
          pending_verify: this.pendingVerify,
          active: this.#ota !== undefined,
          written: this.#ota?.written ?? 0,
          size: Number(this.#ota?.manifest.size ?? 0),
        };
      case "stm_bl":
        return this.#stmBl(message);
      case "stm_blu":
        return this.#stmBlu(message);
      case "cam":
        return this.#cam(message, emit);
      case "arm":
        return this.#arm(message);
      case "stm_watch":
        return this.#stmWatch(message);
      default:
        return { error: "unknown_type" };
    }
  }

  #signed(m: Body): boolean {
    const pem = this.#options.publicKeyPem;
    return pem === undefined || verifyManifest(pem, m as unknown as FirmwareManifest);
  }

  #cmd(cmd: string): Body {
    if (cmd === "STATUS")
      return {
        kind: "status",
        device: "field-ai-esp",
        chip: "ESP32-S3",
        version: this.espVersion,
        device_id: this.#options.id ?? "fa-test",
        wifi: "connected",
        ssid: this.wifi.current,
        rssi: -55,
        cloud: true,
        uptime_ms: 12_345,
        ...(this.profile.kind === "arm"
          ? { role: "arm", arm: { joints: 4, seq_running: false }, cam: { ready: true, sensor: "OV2640" } }
          : { rf_tx_enabled: false }),
        ota: { running: "app0", pending_verify: this.pendingVerify, active: this.#ota !== undefined },
      };
    if (this.profile.kind === "arm" && cmd.startsWith("STM ")) return { kind: "error", error: "no_stm" };
    if (cmd === "STM STATUS") {
      if (this.#bl.active) return { kind: "error", error: "stm_in_bootloader" };
      const healthy = !(this.#options.unhealthyStm ?? []).includes(this.stmVersion);
      return {
        kind: "status",
        device: this.profile.stmDevice,
        version: this.stmVersion,
        ...(this.profile.safeFlag ? { [this.profile.safeFlag]: healthy } : {}),
      };
    }
    if (cmd.startsWith("STM BLU ")) return this.#bluCmd(cmd.slice(8));
    return { ok: true, cmd };
  }

  #wifi(m: Body): Body {
    const base = {
      saved: [...this.wifi.saved],
      current: this.wifi.current,
      rssi: -55,
      preferred: this.wifi.preferred,
    };
    switch (m.op) {
      case "list":
        return { ...base, ok: true };
      case "scan":
        return {
          ...base,
          ok: true,
          visible: [
            { ssid: "site-wifi", rssi: -55 },
            { ssid: "phone-hotspot", rssi: -70 },
          ],
        };
      case "use": {
        const ssid = String(m.ssid ?? "");
        if (!this.wifi.saved.includes(ssid)) return { ...base, ok: false, error: "not_saved" };
        this.wifi.preferred = ssid;
        return { ...base, ok: true, preferred: ssid, switching: ssid !== this.wifi.current };
      }
      case "add": {
        const ssid = String(m.ssid ?? "");
        const pass = String(m.pass ?? "");
        if (!ssid || ssid.length > 32 || pass.length > 63 || (pass.length > 0 && pass.length < 8))
          return { ...base, ok: false, error: "ssid_1_32_pass_8_63" };
        if (!this.wifi.saved.includes(ssid)) this.wifi.saved.push(ssid);
        return { ...base, saved: [...this.wifi.saved], ok: true, added: ssid };
      }
      case "ap":
        return { ...base, ok: true, ap_ssid: "FIELD-AI-test", ap_pass: "abcdefgh" };
      default:
        return { ...base, ok: false, error: "unknown_op" };
    }
  }

  #otaBegin(m: Body): Body {
    this.#ota = undefined;
    if (m.target !== this.profile.espTarget) return { ok: false, error: "wrong_target" };
    if (!this.#signed(m)) return { ok: false, error: "bad_signature" };
    this.#ota = { manifest: m, written: 0, parts: [] };
    return { ok: true, partition: "app1" };
  }

  #otaData(m: Body): Body {
    const ota = this.#ota;
    if (!ota) return { ok: false, error: "no_session" };
    const off = Number(m.off);
    if (off < ota.written) return { ok: true, dup: true, written: ota.written };
    if (off !== ota.written) return { ok: false, error: "out_of_order", written: ota.written };
    const data = Buffer.from(String(m.d ?? ""), "base64");
    ota.parts.push(data);
    ota.written += data.length;
    return { ok: true, written: ota.written };
  }

  #otaEnd(emit: (body: Body) => void): Body {
    const ota = this.#ota;
    if (!ota) return { ok: false, error: "no_session" };
    if (ota.written !== Number(ota.manifest.size)) return { ok: false, error: "incomplete" };
    this.#ota = undefined;
    if (sha256Hex(Buffer.concat(ota.parts)) !== ota.manifest.sha256)
      return { ok: false, error: "sha_mismatch" };
    const version = String(ota.manifest.version);
    setTimeout(() => {
      if (!this.#options.espRollsBack) {
        this.espVersion = version;
        this.pendingVerify = true;
      }
      const body: Body = {
        type: "event",
        event: "online",
        fw: this.espVersion,
        first_online: true,
        pending_verify: this.pendingVerify,
        ...(this.#options.espRollsBack ? { rolled_back: `app1:${version}` } : {}),
      };
      this.#deliver(body);
      emit(body);
    }, this.#options.rebootMs ?? 20);
    return { ok: true, rebooting: true, version };
  }

  #stmWatch(m: Body): Body {
    if (m.op === "board") {
      if (!["lg", "mhi", "toshiba", "rf", "vmi"].includes(String(m.board)))
        return { ok: false, error: "unknown_board" };
      this.stmBoard = String(m.board);
    } else if (m.op !== "status") return { ok: false, error: "unknown_op" };
    return {
      ok: true,
      stm: {
        board: this.stmBoard,
        alive: true,
        device: this.profile.stmDevice,
        version: this.stmVersion,
        frame: 1,
      },
      faults: [],
    };
  }

  #blInfo(): string {
    return `BL OK ver=2 state=${this.#stm.state} seq=${this.#stm.seq} size=4096 crc=00000000`;
  }

  #stmBl(m: Body): Body {
    switch (m.op) {
      case "enter":
        this.#bl.active = true;
        return { ok: true, via: "app_request", info: this.#blInfo(), bl_active: true };
      case "unlock":
        if (!String(m.target ?? "").startsWith("stm-")) return { ok: false, error: "wrong_target" };
        if (!this.#signed(m)) return { ok: false, error: "bad_signature" };
        this.#bl.unlocked = m;
        this.#bl.parts = [];
        this.#bl.next = 0;
        return { ok: true, bl_active: this.#bl.active };
      case "lines": {
        const replies: string[] = [];
        let ok = true;
        for (const line of (m.lines as unknown[]) ?? []) {
          const reply = this.#blLine(String(line));
          replies.push(reply);
          if (!reply.startsWith("BL OK")) {
            ok = false;
            break;
          }
        }
        return { ok, replies, bl_active: this.#bl.active };
      }
      case "exit":
        this.#bl.active = false;
        this.#bl.unlocked = undefined;
        return { ok: true, bl_active: false };
      default:
        return { ok: false, error: "unknown_op" };
    }
  }

  #blLine(line: string): string {
    if (!this.#bl.active) return "BL ERR esp_not_entered";
    if (line === "BL SYNC" || line === "BL INFO") return this.#blInfo();
    if (line === "BL BOOT") {
      this.#bl.active = false;
      this.#bl.unlocked = undefined;
      if (this.#stm.committed) this.stmVersion = this.#stm.committed;
      return "BL OK boot";
    }
    if (line === "BL CONFIRM") {
      this.#stm = { state: "confirmed", seq: this.#stm.seq };
      return this.#blInfo();
    }
    const unlocked = this.#bl.unlocked;
    if (!unlocked) return "BL ERR esp_locked";
    if (line === "BL ERASE") {
      this.#bl.parts = [];
      this.#bl.next = 0;
      return "BL OK erased";
    }
    if (line.startsWith("BL W ")) {
      const [, , offHex = "", hex = ""] = line.split(" ");
      const off = Number.parseInt(offHex, 16);
      const data = Buffer.from(hex, "hex");
      if (off < this.#bl.next) return `BL OK w ${hex8(off + data.length)}`;
      if (off !== this.#bl.next) return "BL ERR esp_out_of_order";
      this.#bl.parts.push(data);
      this.#bl.next += data.length;
      return `BL OK w ${hex8(this.#bl.next)}`;
    }
    if (line.startsWith("BL COMMIT ")) {
      const image = Buffer.concat(this.#bl.parts);
      const [, , size = "", crc = ""] = line.split(" ");
      if (Number(size) !== image.length || crc !== crcHex(image)) return "BL ERR crc";
      if (sha256Hex(image.subarray(0, Number(unlocked.size))) !== unlocked.sha256)
        return "BL ERR esp_sha_mismatch";
      this.#stm = { state: "pending", seq: this.#stm.seq + 1, committed: String(unlocked.version) };
      return this.#blInfo();
    }
    return "BL ERR esp_policy";
  }

  #stmBlu(m: Body): Body {
    if (m.op === "lock") {
      this.#blu.unlocked = undefined;
      return { ok: true };
    }
    if (m.op !== "unlock") return { ok: false, error: "unknown_op" };
    if (!String(m.target ?? "").startsWith("stm-boot-")) return { ok: false, error: "wrong_target" };
    if (!this.#signed(m)) return { ok: false, error: "bad_signature" };
    this.#blu = { unlocked: m, staged: [], checked: false };
    return { ok: true, target: m.target, version: m.version, size: m.size };
  }

  #bluCmd(sub: string): Body {
    const [verb = "", a = "", b = ""] = sub.split(" ");
    if (verb === "INFO") {
      let used = this.bootRegion.length;
      while (used > 0 && this.bootRegion[used - 1] === 0xff) used--;
      return {
        kind: "blu",
        ok: true,
        boot_crc: crcHex(this.bootRegion),
        boot_used: used,
        boot_wrp: this.bootWrp,
      };
    }
    if (verb === "R") {
      const off = Number(a);
      const hex = Buffer.from(this.bootRegion.subarray(off, off + Number(b))).toString("hex");
      return { kind: "blu", ok: true, off, hex };
    }
    if (verb === "PROTECT") {
      this.bootWrp = true;
      return { kind: "blu", ok: true, boot_wrp: true };
    }
    const unlocked = this.#blu.unlocked;
    if (!unlocked) return { kind: "error", ok: false, error: "esp_locked" };
    if (verb === "UNPROTECT") {
      this.bootWrp = false;
      this.#blu.checked = false;
      return { kind: "blu", ok: true, boot_wrp: false };
    }
    if (verb === "ERASE") {
      this.#blu.staged = [];
      return { kind: "blu", ok: true };
    }
    if (verb === "W") {
      const data = Buffer.from(b, "hex");
      const next = Buffer.concat(this.#blu.staged).length;
      if (Number(a) < next)
        return { kind: "blu", ok: true, w: Number(a) + data.length, esp: "already_hashed" };
      if (Number(a) !== next) return { kind: "error", ok: false, error: "esp_out_of_order" };
      this.#blu.staged.push(data);
      return { kind: "blu", ok: true, w: next + data.length };
    }
    const staged = Buffer.concat(this.#blu.staged);
    if (verb === "CHECK") {
      this.#blu.checked = Number(a) === staged.length && b === crcHex(staged);
      return this.#blu.checked
        ? { kind: "blu", ok: true }
        : { kind: "error", ok: false, error: "check_failed" };
    }
    if (verb === "FLASH") {
      if (sha256Hex(staged) !== unlocked.sha256)
        return { kind: "error", ok: false, error: "esp_sha_mismatch" };
      if (!this.#blu.checked || this.bootWrp) return { kind: "error", ok: false, error: "not_checked" };
      const region = new Uint8Array(STM_BOOT_SIZE).fill(0xff);
      region.set(staged);
      this.bootRegion = region;
      return { kind: "blu", ok: true, flashed: staged.length };
    }
    return { kind: "error", ok: false, error: "esp_policy" };
  }

  #cam(m: Body, emit: (body: Body) => void): Body {
    if (this.profile.kind !== "arm") return { error: "unknown_type" };
    const send = (index: number) => {
      const frame = this.#frame;
      if (!frame || frame.parts[index] === undefined) return;
      if ((this.#options.dropChunks ?? []).includes(index) && !this.#dropped.has(index)) {
        this.#dropped.add(index);
        return;
      }
      emit({
        type: "chunk",
        id: frame.id,
        i: index,
        n: frame.parts.length,
        d: frame.parts[index].toString("base64"),
      });
    };
    if (m.op === "info") return { ok: true, ready: true, sensor: "OV2640", res: "VGA", q: 12 };
    if (m.op === "snap") {
      const parts: Buffer[] = [];
      for (let at = 0; at < this.frame.length; at += CAM_CHUNK)
        parts.push(this.frame.subarray(at, at + CAM_CHUNK));
      this.#frame = { id: String(m.id), parts };
      for (let i = 0; i < parts.length; i++) send(i);
      return {
        ok: true,
        snap: String(m.id),
        size: this.frame.length,
        chunks: parts.length,
        chunk: CAM_CHUNK,
        w: 640,
        h: 480,
        format: "jpeg",
        sha256: sha256Hex(this.frame),
      };
    }
    if (m.op === "get") {
      if (!this.#frame || this.#frame.id !== m.snap) return { ok: false, error: "snap_gone" };
      const idx = ((m.idx as unknown[]) ?? []).map(Number);
      for (const index of idx) send(index);
      return { ok: true, queued: idx };
    }
    return { ok: false, error: "unknown_op" };
  }

  #arm(m: Body): Body {
    if (this.profile.kind !== "arm") return { error: "unknown_type" };
    switch (m.op) {
      case "status":
        return {
          ok: true,
          ids: [1, 2, 3, 4],
          deg: [...this.arm.deg],
          torque: this.arm.torque,
          seq: { result: "idle" },
        };
      case "poses":
        return { ok: true, poses: this.arm.poses };
      case "stop":
        return { ok: true };
      case "move": {
        const pose = typeof m.pose === "string" ? this.arm.poses[m.pose] : undefined;
        if (typeof m.pose === "string" && !pose) return { ok: false, error: "bad_pose" };
        const target = pose ?? (m.deg as (number | null)[] | undefined);
        if (!target || target.length !== this.arm.deg.length)
          return { ok: false, error: "deg_needs_4_values" };
        this.arm.deg = target.map((value, i) => value ?? (this.arm.deg[i] as number));
        return { ok: true, started: true, steps: 1 };
      }
      case "torque":
        this.arm.torque = m.on === true;
        return { ok: true };
      case "pose_save":
        this.arm.poses[String(m.name)] = [...this.arm.deg];
        return { ok: true, name: m.name };
      case "pose_del":
        delete this.arm.poses[String(m.name)];
        return { ok: true };
      default:
        return { ok: true, op: m.op };
    }
  }
}
