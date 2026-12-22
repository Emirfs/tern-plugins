/**
 * Boards on USB. The daemon lists the computer's serial ports, keeps a monitor open on each port linked to a
 * box (its lines go to the home's `serial/` and to `device_serial`), resets a board through the port's control
 * lines, finds which board is on which port (reset it, see whose `online` event follows) and flashes images
 * with esptool when esptool is installed. Ports are listed when someone asks and, every few seconds, only
 * while a box is linked to one.
 *
 * Bun has no serial port of its own. On Windows each open port is a small helper: PowerShell compiles a few
 * lines of C# over .NET's `SerialPort` and pipes the port's bytes to stdout and commands from stdin. The port
 * opens with DTR on and RTS off: an ESP32-S3's own USB resets the chip when RTS is on while DTR is off, which
 * is also how `reset` works on purpose. Elsewhere `stty` and `cat` read the port (no reset there).
 */
import { type ChildProcess, execFile, spawn } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync } from "node:fs";
import { basename, join } from "node:path";
import { promisify } from "node:util";
import { errorText, RequestError } from "./errors.ts";
import type { DeviceHomes } from "./homes.ts";
import type { DeviceEvent, SerialLine, UsbPort } from "./types.ts";

const exec = promisify(execFile);

/** USB vendor ids of ESP boards: Espressif's own USB, Silicon Labs CP210x, WCH CH340, FTDI. */
export const ESP_VENDORS: ReadonlySet<string> = new Set(["303A", "10C4", "1A86", "0403"]);
/** Lines kept in memory per box for `device_serial`; the home's log keeps everything. */
export const SERIAL_LINES_KEPT = 1000;
const BAUD = 115_200;
const LIST_EVERY_MS = 3_000;
/** A line with no newline yet is shown after this long. */
const PARTIAL_MS = 300;
/** How long identify waits for a reset board's `online` event. */
export const IDENTIFY_WAIT_MS = 45_000;
/** A colour or cursor code from ESP-IDF's log. */
const ANSI = /\u001b\[[0-9;?]*[A-Za-z]/g;
/** Control characters but tab, which a printed line drops. */
const CONTROL = /[\u0000-\u0008\u000B-\u001F\u007F]/g;

export interface PortInfo {
  port: string;
  description?: string;
  vid?: string;
  pid?: string;
}

/** One open port: bytes in, lines and control out. */
export interface SerialLink {
  write(bytes: Uint8Array): void;
  /** Pulses the reset line (RTS with DTR off) and lets the board run again. */
  reset(): void;
  close(): void;
  onData(listener: (bytes: Uint8Array) => void): void;
  onClose(listener: (reason?: string) => void): void;
}

/** The computer's serial ports and how to open one; a fake in tests. */
export interface SerialSystem {
  list(): Promise<PortInfo[]>;
  open(port: string, baud: number): SerialLink;
  /** How esptool is run here, as a command and its first arguments; undefined when it is not installed. */
  esptool(): Promise<string[] | undefined>;
  /** Runs esptool; each output line as it comes; resolves with the exit code. */
  run(command: string[], line: (text: string) => void): Promise<number>;
}

// The system's serial ports.

/** `USB\VID_303A&PID_1001&MI_00\…` → `{ vid: "303A", pid: "1001" }`. */
export function usbIds(pnpId: string): { vid?: string; pid?: string } {
  const vid = /VID_([0-9A-F]{4})/i.exec(pnpId)?.[1]?.toUpperCase();
  const pid = /PID_([0-9A-F]{4})/i.exec(pnpId)?.[1]?.toUpperCase();
  return { ...(vid ? { vid } : {}), ...(pid ? { pid } : {}) };
}

/** Parses `Get-CimInstance Win32_PnPEntity | ConvertTo-Json` for entries named `… (COMn)`. */
export function parseWindowsPorts(json: string): PortInfo[] {
  if (!json.trim()) return [];
  const parsed = JSON.parse(json) as unknown;
  const rows = (Array.isArray(parsed) ? parsed : [parsed]) as { Name?: string; PNPDeviceID?: string }[];
  const ports = rows.flatMap((row): PortInfo[] => {
    const port = /\((COM\d+)\)/.exec(row.Name ?? "")?.[1];
    if (!port) return [];
    const description = (row.Name ?? "").replace(/\s*\(COM\d+\)\s*$/, "").trim();
    return [{ port, ...(description ? { description } : {}), ...usbIds(row.PNPDeviceID ?? "") }];
  });
  return ports.sort((a, b) => a.port.localeCompare(b.port, undefined, { numeric: true }));
}

/** The C# helper that holds one port open: bytes to stdout; `W <base64>`, `R` and `Q` from stdin. */
const HELPER = `
using System; using System.IO.Ports; using System.Threading;
public static class BoxSerial {
  public static void Run(string name, int baud) {
    var port = new SerialPort(name, baud);
    port.DtrEnable = true; port.RtsEnable = false;
    port.Open();
    var output = Console.OpenStandardOutput();
    var reader = new Thread(() => {
      var buffer = new byte[4096];
      try { while (true) { int n = port.BaseStream.Read(buffer, 0, buffer.Length); if (n <= 0) break; output.Write(buffer, 0, n); output.Flush(); } }
      catch (Exception) {}
      Environment.Exit(3);
    });
    reader.IsBackground = true; reader.Start();
    string line;
    while ((line = Console.In.ReadLine()) != null) {
      if (line.StartsWith("W ")) { var bytes = Convert.FromBase64String(line.Substring(2)); port.Write(bytes, 0, bytes.Length); }
      else if (line == "R") { port.DtrEnable = false; port.RtsEnable = true; Thread.Sleep(150); port.RtsEnable = false; port.DtrEnable = true; }
      else if (line == "Q") break;
    }
    port.Close();
  }
}`;

function powershell(script: string): string[] {
  const encoded = Buffer.from(script, "utf16le").toString("base64");
  return [
    "powershell.exe",
    "-NoProfile",
    "-NonInteractive",
    "-ExecutionPolicy",
    "Bypass",
    "-EncodedCommand",
    encoded,
  ];
}

/** A child process as a `SerialLink`. */
function processLink(
  child: ChildProcess,
  commands: { write(bytes: Uint8Array): void; reset(): void; close(): void },
) {
  const data: ((bytes: Uint8Array) => void)[] = [];
  const closed: ((reason?: string) => void)[] = [];
  let errors = "";
  child.stdout?.on("data", (chunk: Buffer) => {
    for (const listener of data) listener(new Uint8Array(chunk));
  });
  child.stderr?.on("data", (chunk: Buffer) => {
    errors = `${errors}${chunk.toString()}`.slice(-2000);
  });
  let ended = false;
  const end = (reason?: string) => {
    if (ended) return;
    ended = true;
    for (const listener of closed) listener(reason);
  };
  child.on("exit", (code) => end(code === 0 ? undefined : shellError(errors) || `exited ${code}`));
  child.on("error", (error) => end(error.message));
  return {
    ...commands,
    onData: (listener: (bytes: Uint8Array) => void) => data.push(listener),
    onClose: (listener: (reason?: string) => void) => closed.push(listener),
  } satisfies SerialLink;
}

/**
 * Why the port listing failed, in a few words: PowerShell's exit code, a timeout, or the error's first line.
 * The full `Command failed: powershell …` message repeats the whole script and a stack.
 */
export function listFailure(error: unknown): string {
  const failed = error as { code?: unknown; killed?: unknown; stderr?: unknown } | undefined;
  if (failed?.killed === true) return "timed out";
  const stderr = typeof failed?.stderr === "string" ? failed.stderr.trim().split(/\r?\n/, 1)[0] : "";
  if (typeof failed?.code === "number") return `exited ${failed.code}${stderr ? `: ${stderr}` : ""}`;
  if (typeof failed?.code === "string") return failed.code;
  const message = errorText(error);
  return message.trim().split(/\r?\n/, 1)[0] ?? message;
}

export const systemSerial: SerialSystem = {
  async list() {
    if (process.platform === "win32") {
      const [command, ...args] = powershell(
        "[Console]::OutputEncoding = [Text.Encoding]::UTF8; Get-CimInstance Win32_PnPEntity -Filter \"Name LIKE '%(COM%'\" | Select-Object Name,PNPDeviceID | ConvertTo-Json -Compress",
      );
      const { stdout } = await exec(command as string, args, { timeout: 15_000, windowsHide: true });
      return parseWindowsPorts(stdout);
    }
    const names = existsSync("/dev")
      ? readdirSync("/dev").filter((name) => /^(ttyUSB|ttyACM|cu\.usb|cu\.wchusb|cu\.SLAB)/.test(name))
      : [];
    return names.map((name) => {
      const port = `/dev/${name}`;
      try {
        // Linux: /sys/class/tty/<name>/device/../idVendor
        const sys = `/sys/class/tty/${name}/device/..`;
        const vid = readFileSync(join(sys, "idVendor"), "utf8").trim().toUpperCase();
        const pid = readFileSync(join(sys, "idProduct"), "utf8").trim().toUpperCase();
        return { port, vid, pid };
      } catch {
        return { port };
      }
    });
  },
  open(port, baud) {
    if (process.platform === "win32") {
      const script = `$ErrorActionPreference='Stop'; Add-Type -TypeDefinition @'\n${HELPER}\n'@ -ReferencedAssemblies System; [BoxSerial]::Run('${port.replace(/'/g, "")}', ${baud})`;
      const [command, ...args] = powershell(script);
      const child = spawn(command as string, args, { windowsHide: true, stdio: ["pipe", "pipe", "pipe"] });
      return processLink(child, {
        write: (bytes) => child.stdin?.write(`W ${Buffer.from(bytes).toString("base64")}\n`),
        reset: () => child.stdin?.write("R\n"),
        close: () => {
          child.stdin?.write("Q\n");
          setTimeout(() => child.kill(), 1500);
        },
      });
    }
    const flag = process.platform === "darwin" ? "-f" : "-F";
    const child = spawn("sh", ["-c", `stty ${flag} "$0" ${baud} raw -echo && exec cat "$0"`, port], {
      stdio: ["ignore", "pipe", "pipe"],
    });
    return processLink(child, {
      write: (bytes) => {
        void Bun.write(Bun.file(port), bytes).catch(() => {});
      },
      reset: () => {},
      close: () => child.kill(),
    });
  },
  async esptool() {
    const override = process.env.BOXES_ESPTOOL;
    if (override) return [override];
    for (const name of ["esptool", "esptool.exe", "esptool.py"]) {
      const found = Bun.which(name);
      if (found) return [found];
    }
    for (const python of ["python", "python3", "py"]) {
      const found = Bun.which(python);
      if (!found) continue;
      try {
        await exec(found, ["-m", "esptool", "version"], { timeout: 15_000, windowsHide: true });
        return [found, "-m", "esptool"];
      } catch {
        // No esptool in this Python.
      }
    }
    return undefined;
  },
  run(command, line) {
    return new Promise((resolve) => {
      const [program, ...args] = command;
      const child = spawn(program as string, args, { windowsHide: true, stdio: ["ignore", "pipe", "pipe"] });
      let rest = "";
      const take = (chunk: Buffer) => {
        rest += chunk.toString();
        const parts = rest.split(/\r?\n|\r/);
        rest = parts.pop() ?? "";
        for (const part of parts) if (part.trim()) line(part.trim());
      };
      child.stdout?.on("data", take);
      child.stderr?.on("data", take);
      child.on("error", (error) => {
        line(error.message);
        resolve(-1);
      });
      child.on("exit", (code) => {
        if (rest.trim()) line(rest.trim());
        resolve(code ?? -1);
      });
    });
  },
};

// The hub.

interface Monitor {
  port: string;
  link: SerialLink;
  /** Bytes of a line that has no newline yet. */
  partial: string;
  partialTimer?: ReturnType<typeof setTimeout>;
}

export interface SerialHubDeps {
  system: SerialSystem;
  homes(): DeviceHomes;
  devices: {
    list(): { id: string; label: string }[];
    get(id: string): { id: string; label: string } | undefined;
  };
  /** A box's link to a port changed. */
  changed(): void;
  now?: () => number;
  listEveryMs?: number;
  identifyWaitMs?: number;
  /** How long a freshly opened helper gets before it can pulse the reset line. */
  openSettleMs?: number;
}

export class SerialHub {
  #ports: PortInfo[] = [];
  /** How esptool runs here, looked up the first time it is asked for; null: looked up and not installed. */
  #esptool: string[] | null | undefined;
  /** Box id → the port it is linked to, as its home says. */
  readonly #links = new Map<string, string>();
  readonly #monitors = new Map<string, Monitor>();
  readonly #lines = new Map<string, SerialLine[]>();
  /** Boxes whose port is held by a flash: no monitor reopens it meanwhile. */
  readonly #flashing = new Set<string>();
  /** Waiting for some box's `online` while identify resets a board. */
  #onlineWaiter: ((deviceId: string) => void) | undefined;
  #identifying = false;
  #listTimer: ReturnType<typeof setInterval> | undefined;
  #listing: Promise<void> | undefined;
  /** Why the last listing failed, to log a failure once instead of on every poll. */
  #listError: string | undefined;
  #stopped = false;
  readonly #now: () => number;

  constructor(private readonly deps: SerialHubDeps) {
    this.#now = deps.now ?? Date.now;
  }

  /** Reads which box is linked to which port from the homes (at start, and when the boxes or the homes change). */
  reload(): void {
    this.#links.clear();
    for (const device of this.deps.devices.list()) {
      const port = this.deps.homes().usbPort(device.id);
      if (port) this.#links.set(device.id, port);
    }
    this.#pace();
    if (this.#links.size > 0) void this.refresh();
    else this.#sync();
  }

  stop(): void {
    this.#stopped = true;
    clearInterval(this.#listTimer);
    this.#listTimer = undefined;
    for (const deviceId of [...this.#monitors.keys()]) this.#close(deviceId);
  }

  /** The ports are listed again and again only while a box is linked to one. */
  #pace(): void {
    if (this.#links.size > 0 && !this.#listTimer && !this.#stopped)
      this.#listTimer = setInterval(() => void this.refresh(), this.deps.listEveryMs ?? LIST_EVERY_MS);
    else if (this.#links.size === 0 && this.#listTimer) {
      clearInterval(this.#listTimer);
      this.#listTimer = undefined;
    }
  }

  /** Lists the ports again and opens or closes monitors to match the links. */
  refresh(): Promise<void> {
    this.#listing ??= this.#list().finally(() => {
      this.#listing = undefined;
    });
    return this.#listing;
  }

  async #list(): Promise<void> {
    let ports: PortInfo[];
    try {
      ports = await this.deps.system.list();
    } catch (error) {
      // One short line when the reason changes; the poll tries again every few seconds.
      const reason = listFailure(error);
      if (reason !== this.#listError) console.error(`Listing serial ports failed: ${reason}`);
      this.#listError = reason;
      return;
    }
    if (this.#listError !== undefined) {
      console.log("Listing serial ports works again.");
      this.#listError = undefined;
    }
    this.#ports = ports;
    this.#sync();
  }

  /** The computer's serial ports now, with the box linked to each. */
  async ports(): Promise<UsbPort[]> {
    await this.refresh();
    const linked = new Map([...this.#links].map(([deviceId, port]) => [port, deviceId]));
    return this.#ports.map((info): UsbPort => {
      const deviceId = linked.get(info.port);
      return {
        port: info.port,
        ...(info.description ? { description: info.description } : {}),
        ...(info.vid ? { vid: info.vid } : {}),
        ...(info.pid ? { pid: info.pid } : {}),
        esp: info.vid !== undefined && ESP_VENDORS.has(info.vid),
        ...(deviceId ? { deviceId } : {}),
        open: deviceId !== undefined && this.#monitors.get(deviceId)?.port === info.port,
      };
    });
  }

  /** The port a box is linked to. */
  portOf(deviceId: string): string | undefined {
    return this.#links.get(deviceId);
  }

  /** Links a box to a port (undefined unlinks); a port has one box at most. */
  link(deviceId: string, port: string | undefined): void {
    const homes = this.deps.homes();
    if (!this.deps.devices.get(deviceId)) throw new RequestError("This box was removed.");
    if (!homes.pathOf(deviceId)) throw new RequestError("This box has no home folder yet.");
    if (port !== undefined) {
      for (const [other, taken] of [...this.#links])
        if (other !== deviceId && taken === port) {
          homes.setUsbPort(other, undefined);
          this.#links.delete(other);
          this.#close(other);
        }
    }
    if (this.#links.get(deviceId) !== port) this.#close(deviceId);
    homes.setUsbPort(deviceId, port);
    if (port) this.#links.set(deviceId, port);
    else this.#links.delete(deviceId);
    this.#note(deviceId, port ? `Linked to ${port}.` : "Unlinked from its serial port.");
    this.#pace();
    // With the ports as they were last listed at once, and with a fresh listing a moment later.
    this.#sync();
    if (port) void this.refresh();
    this.deps.changed();
  }

  read(deviceId: string, count = 200, filter?: string): SerialLine[] {
    const lines = this.#lines.get(deviceId) ?? [];
    const matching = filter
      ? lines.filter((line) => line.text.toLowerCase().includes(filter.toLowerCase()))
      : lines;
    return matching.slice(-count);
  }

  send(deviceId: string, text: string): void {
    const monitor = this.#monitor(deviceId);
    monitor.link.write(new TextEncoder().encode(`${text}\n`));
    this.#add(deviceId, [{ at: this.#iso(), text, kind: "tx" }]);
  }

  reset(deviceId: string): void {
    const monitor = this.#monitor(deviceId);
    monitor.link.reset();
    this.#note(deviceId, "Reset through the serial port.");
  }

  /** A board event: identify waits for a reset board's `online`. */
  deviceEvent(deviceId: string, event: DeviceEvent): void {
    if (event.name === "online") this.#onlineWaiter?.(deviceId);
  }

  /**
   * Finds the box on each unlinked ESP port: resets the board and links the box whose `online` event follows.
   * Boards reboot one by one. Resolves with what it linked.
   */
  async identify(): Promise<{ deviceId: string; port: string }[]> {
    if (this.#identifying) throw new RequestError("Identifying is already running.");
    const linkedPorts = new Set(this.#links.values());
    const candidates = (await this.ports()).filter((p) => p.esp && !linkedPorts.has(p.port));
    if (candidates.length === 0) throw new RequestError("No unlinked ESP board is on a serial port.");
    this.#identifying = true;
    const found: { deviceId: string; port: string }[] = [];
    try {
      for (const candidate of candidates) {
        const taken = new Set(this.#links.keys());
        let link: SerialLink;
        try {
          link = this.deps.system.open(candidate.port, BAUD);
        } catch {
          continue;
        }
        // What the board prints while it boots belongs to the box found: kept and added once it is known.
        const decoder = new TextDecoder();
        let printed = "";
        link.onData((bytes) => {
          printed = `${printed}${decoder.decode(bytes, { stream: true })}`.slice(-20_000);
        });
        const deviceId = await new Promise<string | undefined>((resolve) => {
          const timer = setTimeout(() => resolve(undefined), this.deps.identifyWaitMs ?? IDENTIFY_WAIT_MS);
          this.#onlineWaiter = (id) => {
            if (taken.has(id)) return;
            clearTimeout(timer);
            resolve(id);
          };
          // The helper needs a moment to open the port before it can pulse the reset line.
          setTimeout(() => link.reset(), this.deps.openSettleMs ?? 1500);
        });
        this.#onlineWaiter = undefined;
        link.close();
        if (deviceId && this.deps.homes().pathOf(deviceId)) {
          this.deps.homes().setUsbPort(deviceId, candidate.port);
          this.#links.set(deviceId, candidate.port);
          this.#note(deviceId, `Found on ${candidate.port}: it came online after that port reset it.`);
          const at = this.#iso();
          const lines = printed
            .split("\n")
            .map(clean)
            .filter(Boolean)
            .map((text) => ({ at, text, kind: "rx" as const }));
          if (lines.length > 0) this.#add(deviceId, lines);
          found.push({ deviceId, port: candidate.port });
        }
      }
    } finally {
      this.#identifying = false;
      this.#onlineWaiter = undefined;
      this.#pace();
      // Give the identify links time to let go of their ports before monitors open them.
      setTimeout(() => this.#sync(), 2000);
      this.deps.changed();
    }
    return found;
  }

  /** How esptool runs here; undefined when it is not installed. */
  async esptool(): Promise<string[] | undefined> {
    if (this.#esptool === undefined) this.#esptool = (await this.deps.system.esptool().catch(() => undefined)) ?? null;
    return this.#esptool ?? undefined;
  }

  /**
   * Writes an image to the board over USB with esptool (`write_flash <offset> <image>`), the monitor closed
   * meanwhile; progress shows as notes in its serial stream. A copy goes to the home's `firmware/`. Resolves
   * with esptool's last lines.
   */
  async flash(deviceId: string, image: string, offset: string): Promise<string> {
    const port = this.#links.get(deviceId);
    if (!port)
      throw new RequestError("Link the device to its serial port first (device_serial link or identify).");
    if (!existsSync(image) || !statSync(image).isFile()) throw new RequestError(`No image file at ${image}.`);
    if (!/^0x[0-9a-f]+$/i.test(offset))
      throw new RequestError("offset is hex, like 0x10000 (an app) or 0x0 (a merged image).");
    // A lookup that found nothing is tried again: esptool may have been installed since.
    if (this.#esptool === null) this.#esptool = undefined;
    const esptool = await this.esptool();
    if (!esptool)
      throw new RequestError(
        "esptool is not installed on this computer: install it (pip install esptool, or esptool.exe on PATH, or BOXES_ESPTOOL) and try again.",
      );
    if (this.#flashing.has(deviceId)) throw new RequestError("A flash is already running on this board.");
    this.#flashing.add(deviceId);
    this.#close(deviceId);
    const tail: string[] = [];
    let shown = -10;
    this.#note(deviceId, `Flashing ${basename(image)} at ${offset} over ${port}…`);
    try {
      // The port needs a moment after the monitor lets go of it.
      await new Promise((resolve) => setTimeout(resolve, 1200));
      const code = await this.deps.system.run(
        [...esptool, "--chip", "auto", "--port", port, "--baud", "921600", "write_flash", offset, image],
        (text) => {
          tail.push(text);
          if (tail.length > 30) tail.shift();
          const percent = Number(/\((\d+) ?%\)/.exec(text)?.[1] ?? Number.NaN);
          if (Number.isFinite(percent)) {
            if (percent >= shown + 10 || percent === 100) {
              shown = percent;
              this.#note(deviceId, `Flashing: ${percent} %`);
            }
          } else if (/error|fatal|failed|hash of data verified|leaving|hard resetting/i.test(text))
            this.#note(deviceId, `esptool: ${text}`);
        },
      );
      if (code !== 0) throw new RequestError(`esptool failed (exit ${code}):\n${tail.slice(-8).join("\n")}`);
      const home = this.deps.homes().pathOf(deviceId);
      if (home) {
        mkdirSync(join(home, "firmware"), { recursive: true });
        const stamp = new Date(this.#now()).toISOString().replace(/[:.]/g, "-");
        copyFileSync(image, join(home, "firmware", `${stamp}-${offset}-${basename(image)}`));
      }
      this.#note(deviceId, `Flashed ${basename(image)} at ${offset}.`);
      return tail.slice(-8).join("\n");
    } catch (error) {
      this.#note(deviceId, `Flash failed: ${errorText(error).split("\n")[0]}`);
      throw error;
    } finally {
      this.#flashing.delete(deviceId);
      this.#sync();
    }
  }

  // Monitors.

  #monitor(deviceId: string): Monitor {
    const monitor = this.#monitors.get(deviceId);
    if (monitor) return monitor;
    const port = this.#links.get(deviceId);
    if (!port) throw new RequestError("This device is not linked to a serial port.");
    if (this.#flashing.has(deviceId)) throw new RequestError("The board is being flashed.");
    throw new RequestError(`${port} is not on this computer now; plug the board in.`);
  }

  /** Opens a monitor for every linked box whose port is here, and closes those whose port or link went away. */
  #sync(): void {
    if (this.#identifying || this.#stopped) return;
    const present = new Set(this.#ports.map((p) => p.port));
    for (const [deviceId, monitor] of [...this.#monitors])
      if (this.#links.get(deviceId) !== monitor.port || !present.has(monitor.port)) this.#close(deviceId);
    for (const [deviceId, port] of this.#links)
      if (present.has(port) && !this.#monitors.has(deviceId) && !this.#flashing.has(deviceId))
        this.#open(deviceId, port);
  }

  #open(deviceId: string, port: string): void {
    let link: SerialLink;
    try {
      link = this.deps.system.open(port, BAUD);
    } catch (error) {
      this.#note(deviceId, `Opening ${port} failed: ${errorText(error)}`);
      return;
    }
    const monitor: Monitor = { port, link, partial: "" };
    this.#monitors.set(deviceId, monitor);
    const decoder = new TextDecoder();
    link.onData((bytes) => this.#take(deviceId, monitor, decoder.decode(bytes, { stream: true })));
    link.onClose((reason) => {
      if (this.#monitors.get(deviceId) !== monitor) return;
      this.#flushPartial(deviceId, monitor);
      this.#monitors.delete(deviceId);
      this.#note(deviceId, `${port} closed${reason ? `: ${reason}` : ""}.`);
    });
    this.#note(deviceId, `Reading ${port} at ${BAUD} baud.`);
  }

  #close(deviceId: string): void {
    const monitor = this.#monitors.get(deviceId);
    if (!monitor) return;
    this.#monitors.delete(deviceId);
    this.#flushPartial(deviceId, monitor);
    try {
      monitor.link.close();
    } catch {
      // Gone already.
    }
  }

  #take(deviceId: string, monitor: Monitor, text: string): void {
    clearTimeout(monitor.partialTimer);
    const parts = `${monitor.partial}${text}`.split("\n");
    monitor.partial = parts.pop() ?? "";
    const at = this.#iso();
    const lines = parts.map((part) => ({ at, text: clean(part), kind: "rx" as const }));
    if (lines.length > 0) this.#add(deviceId, lines);
    if (monitor.partial)
      monitor.partialTimer = setTimeout(() => this.#flushPartial(deviceId, monitor), PARTIAL_MS);
  }

  #flushPartial(deviceId: string, monitor: Monitor): void {
    clearTimeout(monitor.partialTimer);
    if (!monitor.partial) return;
    const text = clean(monitor.partial);
    monitor.partial = "";
    if (text) this.#add(deviceId, [{ at: this.#iso(), text, kind: "rx" }]);
  }

  #note(deviceId: string, text: string): void {
    this.#add(deviceId, [{ at: this.#iso(), text, kind: "note" }]);
  }

  #add(deviceId: string, lines: SerialLine[]): void {
    const kept = this.#lines.get(deviceId) ?? [];
    kept.push(...lines);
    if (kept.length > SERIAL_LINES_KEPT) kept.splice(0, kept.length - SERIAL_LINES_KEPT);
    this.#lines.set(deviceId, kept);
    try {
      this.deps.homes().serial(deviceId, lines);
    } catch (error) {
      console.error(`Writing the serial log of ${deviceId} failed: ${errorText(error)}`);
    }
  }

  #iso(): string {
    return new Date(this.#now()).toISOString();
  }
}

/** A printed line without colour codes, carriage returns and other control characters. */
function clean(text: string): string {
  return text.replace(ANSI, "").replace(CONTROL, "").trimEnd();
}

/** The last error line of a helper, without PowerShell's CLIXML wrapping. */
export function shellError(stderr: string): string {
  const errors = [...stderr.matchAll(/<S S="Error">([^<]*)<\/S>/g)].map((match) =>
    (match[1] ?? "").replace(/_x000D_|_x000A_/g, "").trim(),
  );
  const lines = errors.length > 0 ? errors : stderr.split("\n").map((line) => line.trim());
  return lines.filter((line) => line && !line.startsWith("#< CLIXML")).at(-1) ?? "";
}
